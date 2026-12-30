-- | The worker keeps a GHC session for each target and set of session
-- flags. See Note [How the worker works].
module Worker (Worker, withWorker, compileRequest, shutdown) where

import Control.Concurrent (forkIO, getNumCapabilities)
import Control.Concurrent.MVar
import Control.Exception (SomeAsyncException, SomeException, finally, fromException, mask, mask_, throwIO, try, uninterruptibleMask_)
import Control.Monad (when)
import Data.IORef
import Data.List (partition, sortOn)
import qualified Data.Map as M
import Data.Maybe (isJust)
import qualified Data.Set as Set
import Foreign.C.Types (CInt (..))
import System.Directory (createDirectoryIfMissing)
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory)
import System.IO (hPutStrLn, stderr)
import Text.Read (readMaybe)

import GHC (getSession, mkModuleName, runGhc)
import GHC.Driver.Env (hsc_NC)
import GHC.Types.Name.Cache (NameCache)
import GHC.Clock (getMonotonicTime)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import GHC.Types.SourceError (SourceError)
import GHC.Unit.Finder.Types (FinderCache)
import GHC.Unit.Types (IsBootInterface (..))
import Control.Monad.IO.Class (liftIO)

import Compat (sharedFileHashes)
import Request
import Session

type SessionKey = (String, [String])

-- | The worker makes a session when the first request for its target and
-- flags arrives (see Note [How the worker works]). It keeps the interfaces it
-- has read until the worker drops it (see Note [Dropping the idle
-- sessions]).
data Worker = Worker
  { wCompiler :: String -- the GHC that the requests name
  , wLibdir :: FilePath -- the libdir that the requests name
  , wSessions :: MVar (M.Map SessionKey Entry) -- the sessions, by their requests' session keys (see compileRequest)
  , wSessionLimits :: SessionLimits
  , wCompiled :: MVar (M.Map String (Set.Set Node)) -- the modules compiled so far for each target
  , wVerbose :: Bool -- whether to log each compile and each session made or dropped (BUCK2_GHC_WORKER_VERBOSE)
  , wFiles :: FinderCache -- holds the file hashes that the sessions share (see Note [Hashing the libraries] in Session)
  , wNames :: NameCache -- the name cache that the sessions share (see Note [One name cache for all the sessions] in Session)
  , wShared :: Shared -- everything else that the sessions share
  , wMode :: SessionMode -- how the sessions compile (BUCK2_GHC_WORKER_SESSION_MODE)
  }

-- See Note [Dropping the idle sessions].
data SessionLimits = CombinedLimit Int | SeparateLimits Int Int

-- We can only classify a session once GHC has parsed its flags and the
-- worker has checked for boot files. Until then the session is in use
-- and cannot be dropped.
data SessionGroup = Starting | Light | Heavy deriving (Eq)

-- | A session in the worker's map, and how it is being used. The session
-- may have been made, may still be being made, or may have failed.
data Entry = Entry
  { eSession :: MVar (Either SomeException GhcSession) -- empty while the session is being made
  , eGroup :: SessionGroup
  , eInFlight :: Int -- the number of requests using the session
  , eLastDone :: Double -- when the session's last compile finished
  , eFinished :: Bool -- whether all the modules of the session's target have been compiled
  }

-- | Start the worker for the GHC and libdir that the first request names,
-- and run the given action with it. While the action runs, GHC's signal
-- handlers are installed, so buck2's SIGTERM arrives as a 'Signal'
-- exception.
withWorker :: Request -> (Worker -> IO a) -> IO a
withWorker first k = do
  sessions <- newMVar M.empty
  verbose <- isJust <$> lookupEnv "BUCK2_GHC_WORKER_VERBOSE"
  setting <- lookupEnv "BUCK2_GHC_WORKER_SESSIONS"
  limits <- case setting >>= readMaybe of
    Just limit -> pure (CombinedLimit limit)
    Nothing -> do
      capabilities <- getNumCapabilities
      pure (SeparateLimits (4 * capabilities) capabilities)
  compiled <- newMVar M.empty
  files <- sharedFileHashes
  shared <- newShared
  mode <- lookupEnv "BUCK2_GHC_WORKER_SESSION_MODE" >>= \m -> case m of
    Nothing -> pure AutoSessions
    Just "auto" -> pure AutoSessions
    Just "make" -> pure MakeSessions
    Just other -> fail ("buck2-ghc-worker: BUCK2_GHC_WORKER_SESSION_MODE is " ++ other ++ ", not auto or make")
  -- See Note [Starting the object linker once].
  initLinker 1
  -- The session that `runGhc` makes is never used to compile anything. It
  -- is there for two things: GHC's signal handlers, which turn SIGTERM into
  -- a 'Signal' exception, and its name cache, which all the sessions share
  -- (see Note [One name cache for all the sessions] in Session). The
  -- sessions that compile are made on demand, by withSession.
  runGhc (Just (reqLibdir first)) $ do
    names <- hsc_NC <$> getSession
    liftIO (k (Worker (reqCompiler first) (reqLibdir first) sessions limits compiled verbose files names shared mode))

-- | Start the runtime's object linker (see Note [Starting the object linker
-- once]). A non-zero argument makes the linker keep the CAFs of the code it
-- loads, which is what GHC's interpreter asks for.
foreign import ccall unsafe "initLinker_" initLinker :: CInt -> IO ()

-- | Drop finished sessions first, then the least recently used idle
-- sessions over each limit. The caller must end the removed sessions.
-- See Note [Dropping the idle sessions].
dropIdle :: Worker -> M.Map SessionKey Entry -> (M.Map SessionKey Entry, [Entry])
dropIdle w m = (foldr M.delete m (map fst gone), map snd gone)
  where
    entries = M.toList m
    group kind = filter ((== kind) . eGroup . snd) entries
    gone = case wSessionLimits w of
      CombinedLimit limit -> evict limit entries
      SeparateLimits light heavy -> evict light (group Light) ++ evict heavy (group Heavy)
    evict limit sessions =
      let (finished, idle) = partition (eFinished . snd) (filter ((== 0) . eInFlight . snd) sessions)
       in finished ++ take (length sessions - length finished - limit) (sortOn (eLastDone . snd) idle)

-- | Record that the session has compiled a module of its target. Once every
-- module of the target has been compiled, mark all the target's sessions
-- finished, so that they are dropped when idle. A target whose dependency
-- analysis failed is never finished, since there is no list of its modules
-- to count against.
compiledIn :: Worker -> String -> GhcSession -> Node -> IO ()
compiledIn w target s n = mask_ $ do
  finished <- modifyMVar (wCompiled w) $ \m -> do
    let done = Set.insert n (M.findWithDefault Set.empty target m)
    pure (M.insert target done m, maybe False (`Set.isSubsetOf` done) (gsModules s))
  when finished $ do
    let finish (name, _) entry
          | name == target = entry{eFinished = True}
          | otherwise = entry
    uninterruptibleMask_ $ modifyMVar_ (wSessions w) (pure . M.mapWithKey finish)
    when (wVerbose w) $ hPutStrLn stderr ("buck2-ghc-worker: " ++ target ++ " finished")

-- | End the dropped sessions in a thread of their own, so that the request
-- that dropped them can be answered without waiting for the sessions'
-- external interpreters to stop. If a session can't be ended, the error is
-- logged and the session's temporary files are left behind. The second
-- argument is the number of sessions left, for the log.
endDropped :: Worker -> Int -> [Entry] -> IO ()
endDropped _ _ [] = pure ()
endDropped w left gone = do
  _ <- forkIO $ mapM_ (\e -> tryNonAsync (endEntry e) >>= either (\err -> hPutStrLn stderr ("buck2-ghc-worker: ending a session: " ++ show err)) pure) gone
  -- Don't run a major GC to reclaim the dropped sessions' memory now. Once
  -- the worker has loaded libraries for Template Haskell, every major GC
  -- checks each static closure against those libraries, which is slow, and
  -- a shared worker drops sessions all the time.
  when (wVerbose w) $ hPutStrLn stderr ("buck2-ghc-worker: " ++ show (length gone) ++ " idle sessions dropped, " ++ show left ++ " left")

-- | End the entry's session, if it was made successfully.
endEntry :: Entry -> IO ()
endEntry e = tryReadMVar (eSession e) >>= mapM_ (either (const (pure ())) endSession)

-- | End every session, before the worker exits. In verbose mode, also log
-- the worker's peak memory, its largest live heap, the time it spent
-- collecting garbage, and the CPU time of its mutator and of its
-- collections, if the RTS collects these statistics (+RTS -T).
shutdown :: Worker -> IO ()
shutdown w = do
  readMVar (wSessions w) >>= mapM_ endEntry . M.elems
  enabled <- getRTSStatsEnabled
  when (wVerbose w && enabled) $ do
    stats <- getRTSStats
    hPutStrLn stderr ("buck2-ghc-worker: peak memory " ++ show (max_mem_in_use_bytes stats `div` 2 ^ (20 :: Int)) ++ " MB, max live " ++ show (max_live_bytes stats `div` 2 ^ (20 :: Int)) ++ " MB, GC " ++ show (gc_elapsed_ns stats `div` 10 ^ (6 :: Int)) ++ " ms")
    hPutStrLn stderr ("buck2-ghc-worker: CPU mutator " ++ show (mutator_cpu_ns stats `div` 10 ^ (6 :: Int)) ++ " ms, GC " ++ show (gc_cpu_ns stats `div` 10 ^ (6 :: Int)) ++ " ms")

-- | Run an action in the session for the request's session key, making
-- the session first if there is none yet. If the session can't be made,
-- this request fails with the reason, and so do the requests that were
-- waiting for the session. The next request with the same key tries to
-- make it again. If the request that is making the session is cancelled
-- instead, one of the waiting requests makes it again, and the others wait
-- for that one.
withSession :: Worker -> SessionKey -> Request -> (GhcSession -> IO a) -> IO a
withSession w key r k = mask $ \restore -> do
  -- Asynchronous exceptions are masked here, except while the session is
  -- being made and while it is used. If a request were cancelled anywhere
  -- else, it could leave its entry's session never filled in, so that the
  -- requests waiting for the session would block for ever. Or it could
  -- leave the entry's count of requests in flight too high, so that the
  -- session would never be dropped.
  (var, fresh) <- modifyMVar (wSessions w) $ \m -> case M.lookup key m of
    Just e -> pure (M.insert key e{eInFlight = eInFlight e + 1} m, (eSession e, False))
    Nothing -> do
      v <- newEmptyMVar
      pure (M.insert key (Entry v Starting 1 0 False) m, (v, True))
  -- `ours f` applies f to the entry that this request counted itself in, if
  -- that entry is still in the map. It may not be. If making the session
  -- failed, the request that was making it removed the entry, and another
  -- request may since have added a new entry for the same key. (The waits
  -- for the lock below are uninterruptible, since the lock is only held
  -- briefly.)
  let ours f = M.update (\e -> Just (if eSession e == var then f e else e)) key
      -- `done` counts the request out of its session, and drops idle
      -- sessions. It does both while holding the lock on the sessions. A
      -- request also holds that lock while it counts itself in, so no
      -- request can be using a session that is dropped here.
      done = do
        t <- getMonotonicTime
        (left, gone) <- uninterruptibleMask_ $ modifyMVar (wSessions w) $ \m -> do
          let (m', gone) = dropIdle w (ours (\e -> e{eInFlight = eInFlight e - 1, eLastDone = t}) m)
          pure (m', (M.size m', gone))
        endDropped w left gone
  (`finally` done) $ do
    when fresh $ do
      t0 <- getMonotonicTime
      made <- try (restore (newSession (wLibdir w) (wFiles w) (wNames w) (wShared w) (wMode w) r))
      t1 <- getMonotonicTime
      -- If making the session failed, remove its entry before the waiting
      -- requests see the failure. Then a waiting request that makes the
      -- session again, or the next request with this key, makes a new
      -- entry rather than finding the failed one.
      uninterruptibleMask_ $ modifyMVar_ (wSessions w) $ \sessions -> pure $ case made of
        Left _ -> M.filter ((/= var) . eSession) sessions
        Right session ->
          let group = if gsOneShot session && not (usesExternalInterpreter session) then Light else Heavy
           in ours (\e -> e{eGroup = group}) sessions
      putMVar var made
      when (wVerbose w) $ hPutStrLn stderr ("buck2-ghc-worker: a " ++ either (const "") (\s -> if gsOneShot s then "one-shot " else "--make ") made ++ "session for the flags of " ++ reqModPath r ++ " in " ++ show (round ((t1 - t0) * 1000) :: Int) ++ "ms")
      either (\e -> when (isAsync e) (throwIO e)) (const (pure ())) made
    made <- readMVar var
    case made of
      -- The request that was making the session was cancelled. That isn't
      -- a failure of this request, so start again, which makes the session
      -- unless another waiting request has already started to.
      Left e | isAsync e, not fresh -> restore (withSession w key r k)
      _ -> either throwIO (restore . k) made
  where
    isAsync e = isJust (fromException e :: Maybe SomeAsyncException)

-- | Compile the request's module in the session for its session key. It
-- returns the exit code for buck2, and the compile's diagnostics as text.
--
-- The session key pairs the target with a list that stands for the
-- request's session flags. The flags themselves will do, but they can
-- be thousands of strings, which are slow to compare on every request.
--
-- A request that names a different GHC or libdir from the worker's fails
-- with exit code 2. The worker makes all of its sessions with its own
-- libdir, so it can't compile a request for another.
compileRequest :: Worker -> [String] -> Request -> IO (Int, String)
compileRequest w flags r
  | reqCompiler r /= wCompiler w =
      pure (2, "buck2-ghc-worker: this worker runs " ++ wCompiler w ++ ", the request names " ++ reqCompiler r ++ "\n")
  | reqLibdir r /= wLibdir w =
      pure (2, "buck2-ghc-worker: this worker uses the libdir " ++ wLibdir w ++ ", the request names " ++ reqLibdir r ++ "\n")
  | otherwise = do
      -- The worker lives for one build, in which buck2 compiles each module
      -- once. Its sessions rely on that: what they keep of a module is
      -- never replaced (see 'Homes' in Session).
      let target = reqTarget r
      done <- M.findWithDefault Set.empty target <$> readMVar (wCompiled w)
      if requestNode r `Set.member` done
        then pure (2, "buck2-ghc-worker: this worker has already compiled " ++ reqModPath r ++ " in " ++ target ++ ", and a worker lives for one build\n")
        else do
          diagnostics <- newIORef []
          t0 <- getMonotonicTime
          result <- tryNonAsync $ withSession w (target, flags) r $ \s ->
            compile s (\d -> modifyIORef' diagnostics (d :)) r >>= compiledIn w target s
          t1 <- getMonotonicTime
          ds <- reverse <$> readIORef diagnostics
          when (wVerbose w) $ hPutStrLn stderr ("buck2-ghc-worker: " ++ reqModPath r ++ " " ++ show (round ((t1 - t0) * 1000) :: Int) ++ "ms")
          let text = map diagText ds
          -- The messages are the action's diagnostics output as well as its
          -- answer.
          answered (reqDiagnostics r) $ case result of
            Right () | not (any diagIsError ds) -> (0, unlines text)
            Right () -> (1, unlines text)
            -- compileOne throws a compile's errors as a SourceError rather than
            -- logging them. (In --make mode, GHC's driver catches and logs them
            -- after the compile.) The errors from summarising the source arrive
            -- the same way.
            Left e -> case fromException e :: Maybe SourceError of
              Just se -> (1, unlines (text ++ [show se]))
              -- Other failures, such as a splice that couldn't load the code
              -- it runs, come with no location, so they get the source's, as
              -- GHC's errors have.
              Nothing -> (1, unlines (text ++ [reqSource r ++ ": error:"] ++ map ("    " ++) (lines (dropWhile (== '\n') (show e)))))

-- | Write an answer's messages to the given file, and give the answer.
answered :: FilePath -> (Int, String) -> IO (Int, String)
answered file answer = do
  createDirectoryIfMissing True (takeDirectory file)
  writeFile file (snd answer)
  pure answer

-- | The node that the request compiles: its module, or its module's boot
-- interface.
requestNode :: Request -> Node
requestNode r = (mkModuleName [if c == '/' then '.' else c | c <- reqModPath r], if reqBoot r then IsBoot else NotBoot)

{- Note [How the worker works]

buck2 starts the worker as a persistent worker (see Note [The persistent
worker] in compile_per_module.bzl). It sends the worker each module's
compile action as a request, which holds the action's arguments, over gRPC
on a Unix socket. The worker compiles the requests concurrently, each in
the thread that received it, and answers each one with the compile's exit
code and diagnostics. One worker serves many targets.

Terms

- Request: one module to compile (see Request). When buck2 runs the action
  without the worker, the compile tool
  (prelude/haskell/tools/ghc-api/PerModuleCompile.hs) takes the same
  request.
- Session flags: the flags of a request that are the same for all the
  modules of its target. A target that is built in several ways (static,
  shared, profiled) has a different set of session flags for each way.
- Session: a GHC session for one target and set of flags. It keeps the
  interfaces it has read. The worker makes a session when the first
  request with its flags arrives, and drops it when it is no longer needed.
- Home modules: the modules of the session's target. In a --make session,
  each compile gets a home package table of its own (see Note [Each
  compile's home modules] in Session).
- Boot interface: the interface of a module's .hs-boot file. A
  {-# SOURCE #-} import of the module sees the boot interface instead of
  the module itself.

The modules

- Main: the process. It starts the worker when the first request arrives,
  and exits on buck2's SIGTERM, or when buck2 has gone away.
- Grpc and Proto: buck2's worker protocol.
- Request: a request's arguments, and the flags of its session.
- Worker: the sessions, and when to drop them (see Note [Dropping the idle
  sessions]).
- Session: compiling a request in a session (see Note [The session's
  state], and the Notes after it).
- DepFile: writing the .abi file and the dep file that the rules need as
  well as GHC's own outputs.
- Compat: the parts of the GHC API that differ between the GHC versions
  that the worker can be built with.
-}

{- Note [Starting the object linker once]

1. The problem

The runtime has one object linker per process. Each session's interpreter
starts the linker the first time it runs code, by calling initLinker_.
That function is meant to be safe to call more than once. But it records
whether it has already run in a flag that it neither locks nor sets
atomically. So if two sessions ran their first splices at the same time,
both would fill the linker's symbol table, the chains in the table's hash
buckets would form loops, and both compiles would hang. (GHC's --make never
hits this, because it has only one interpreter, which starts the linker
once.)

2. The solution

The worker starts the linker itself when the worker starts, before any
session can. When a session's interpreter calls initLinker_ later, the
flag is already set, and the call does nothing.
-}

{- Note [Dropping the idle sessions]

1. The problem

A --make session keeps every interface it has read, which can be a few
hundred MB for a large package. A one-shot session keeps little of its
own, since the interfaces it reads go into shared state (see Note
[One-shot sessions] in Session). But either kind of session can also
keep an external interpreter process alive. buck2 keeps the
worker until the end of the build, and one worker serves many targets (see
Note [The persistent worker] in compile_per_module.bzl). If the worker kept
every session, a clean build of a large project would use more memory than
the machine has.

So the worker has to drop sessions. But dropping a session that is still
needed costs time. The next request with its flags makes the session again.
Even a one-shot session has to analyse the target's sources again. A
--make session also has to read its imports from disk again. And a
session is often idle while it is still needed. buck2
starts each module as soon as its imports are compiled, so many targets are
part-built at once. Each of them is waiting for a slow module, either one
of its own or one of a dependency's, and there are more such targets than
compiles running at once (-j).

2. The solution

After each compile, the worker drops the idle sessions of every finished
target (see 3). By default it then applies two limits independently.

  - For --make sessions and any session with an external interpreter,
    the limit is the number of capabilities. This bounds the number of
    private copies of interfaces and interpreter processes that we keep.
  - For the other one-shot sessions, the limit is four times the number
    of capabilities. This leaves room for more part-built targets without
    letting them displace sessions that would have to reload interfaces.

The rules can set BUCK2_GHC_WORKER_SESSIONS from per_module_worker_sessions
in the buckconfig. This replaces both limits with one limit across all
sessions.

Each limit counts sessions in use as well as idle ones. If a group is
over its limit, the worker drops the least recently used idle sessions
in that group. The limit never stops a compile from running, but it can
make the worker drop a session as soon as its compile is done.

3. Finished targets

The request identifies a target by its label and the way it is built
(static, shared, profiled). Each way can compile the same module once,
even though they share a unit id. A target is finished once the worker
has compiled every module and boot interface that GHC's analysis found.
The worker counts compiles across all the target's sessions because it
may have dropped a session and made it again.

A target that is only partly built never finishes, and its sessions are
only dropped because of the limit. That happens when a single module is
requested on its own, when a build needs only some of a target's modules,
in an incremental build, and when a module fails to compile. It also
happens when GHC's analysis of the target fails (because a module's imports
don't parse, for example), since that leaves no list of modules to count
against. If a target is requested again after it has finished, its session
is simply made again. That costs time, but never compiles anything wrongly.

4. Measurements

These are the results on the bench's `project` workload (bench/Main.hs),
where all 30 targets are part-built at once, at -j8, with limits
(BUCK2_GHC_WORKER_SESSIONS) of 4, 16 and 32. The command was
`cabal bench --benchmark-options='8 3 project'`.

  limit   one-shot sessions                    --make sessions
          made     wall         peak         made     wall         peak
  4       120-124  21.8-24.7s   5.1-5.2 GB   120-122  38.0-44.6s   2.4-2.5 GB
  16      93-95    22.2-24.7s   5.2 GB       91-93    32.9-40.3s   5.1-5.5 GB
  32      30       23.1-25.2s   5.2 GB       30       22.5-23.1s   5.2 GB

On this workload the one-shot sessions are cheap to recreate. For
--make sessions the limit trades memory for speed.

The factor of four for one-shot sessions comes from a larger build.
With 16 capabilities and buck2 -j4, about 70 of its 115 targets were
part-built at once. We replayed five traces of the build with different
limits for one-shot sessions. A limit of 48 gave 210-225 session creations
in total. A limit of 64 gave 143-151, and a limit of 80 gave 128. Four
sessions per capability therefore avoided most of the repeated work.
There is still a cost to keeping more sessions because each retains its
own module graph.

5. The alternatives

  - Dropping sessions after a timeout doesn't bound the memory. With a
    timeout of thirty seconds, for example, the worker holds on to the
    sessions of every target finished in the last half minute, however
    many there are.
  - Dropping sessions above a memory threshold would overshoot. The RTS
    only knows the size of the live heap after a major GC, and a dropped
    session's memory only comes back at the next major GC.
  - Exiting the worker doesn't work. buck2 keeps the worker it started
    until the build is done. Once the worker has exited, buck2 fails each
    action it sends to it, rather than starting another worker.
  - Keeping just the sessions that have requests still to come isn't
    possible, because the worker can't see those requests. buck2 only sends
    an action when it runs it. The worker could guess, from the targets
    that have a module whose imports are all compiled. But when many
    targets advance in turn, all of them have such a module, and some
    sessions must be dropped all the same.

After the worker drops sessions, the memory that the process still holds
is the RTS's own. It is the allocation area, which the RTS never gives back
(hence the small default -A in the cabal file), and the part of the heap's
peak that the RTS keeps.
-}
