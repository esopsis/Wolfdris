||| Resolving Idris foreign functions to Wolfram Language implementations.
|||
||| Lookup order: the table below (keyed by the full Idris name), then a
||| `wolfram:` spec on the declaration, else a compile-time error.
module Wolfdris.Foreign

import Core.Name
import Data.List
import Data.Maybe
import Data.String
import Wolfdris.Mangle

%default covering

||| Concurrency operations that never block, so they are ordinary foreigns:
||| creating a handle, reading the thread id, a non-blocking poll.
export
concurrencyTable : List (String, String)
concurrencyTable =
  [ ("Prelude.IO.prim__fork", "forkThread")
  , ("System.Concurrency.prim__makeChannel", "newChannel")
  , ("System.Concurrency.prim__makeMutex", "newMutex")
  , ("System.Concurrency.prim__makeCondition", "newCond")
  , ("System.Concurrency.prim__makeSemaphore", "newSem")
  , ("System.Concurrency.prim__makeBarrier", "newBarrier")
  , ("System.Concurrency.prim__getThreadId", "threadIdH")
  , ("System.Concurrency.prim__setThreadData", "setThreadDataH")
  , ("System.Concurrency.prim__getThreadData", "getThreadDataH")
  , ("System.Concurrency.prim__channelGetNonBlocking", "chanGetNB")
  ]

||| Other operations that block and so also need the continuation, but are
||| not themselves concurrency: a program that only sleeps has no threads,
||| so it must not be treated as threaded (no yield checks) -- it just needs
||| the sleep to be able to park if threads do exist.
export
blockingTable : List (String, String)
blockingTable =
  [ ("System.prim__sleep", "sleepSec")
  , ("System.prim__usleep", "sleepMicro")
  ]

||| Foreigns whose implementation needs the continuation, because it may
||| suspend the calling thread instead of returning: the runtime decides
||| whether to continue (`k[v]`) or park `k` on a wait queue and run
||| another thread. Emitted as `impl[args..., k]` rather than the usual
||| `k[impl[args...]]` -- a value handed back through `k` cannot transfer
||| control, which is exactly what blocking has to do. The ones that only
||| wake another thread (signal, post, release) are here too, since they
||| are written in the same style.
export
cpsForeignTable : List (String, String)
cpsForeignTable =
  [ ("Prelude.IO.prim__threadWait", "threadWaitH")
  , ("System.Concurrency.prim__channelGet", "chanGet")
  , ("System.Concurrency.prim__channelPut", "chanPut")
  , ("System.Concurrency.prim__channelGetWithTimeout", "chanGetTimeout")
  , ("System.Concurrency.prim__mutexAcquire", "mutexAcq")
  , ("System.Concurrency.prim__mutexRelease", "mutexRel")
  , ("System.Concurrency.prim__conditionWait", "condWait")
  , ("System.Concurrency.prim__conditionWaitTimeout", "condWaitTimeout")
  , ("System.Concurrency.prim__conditionSignal", "condSignal")
  , ("System.Concurrency.prim__conditionBroadcast", "condBroadcast")
  , ("System.Concurrency.prim__semaphorePost", "semPost")
  , ("System.Concurrency.prim__semaphoreWait", "semWait")
  , ("System.Concurrency.prim__barrierWait", "barWait")
  ] ++ blockingTable

||| Idris name -> runtime function (in the WolfdrisRT` context). Runtime
||| functions receive every argument, including the world token.
foreignTable : List (String, String)
foreignTable =
  [ ("Prelude.IO.prim__putStr", "putStr")
  , ("Prelude.IO.prim__putChar", "putChar")
  , ("Prelude.IO.prim__getStr", "getStr")
  , ("Prelude.IO.prim__getChar", "getChar")
  , ("Prelude.Types.fastPack", "fastPack")
  , ("Prelude.Types.fastUnpack", "fastUnpack")
  , ("Prelude.Types.fastConcat", "fastConcat")
  , ("Data.Double.nan", "doubleNaN")
  , ("Data.Double.inf", "doubleInf")
  , ("Data.Double.epsilon", "doubleEpsilon")
  , ("Data.Double.unitRoundoff", "doubleUnitRoundoff")
  -- pointers
  , ("PrimIO.prim__nullAnyPtr", "isNullPtr")
  , ("PrimIO.prim__getNullAnyPtr", "nullPtrConst")
  , ("Prelude.IO.prim__getString", "getString")
  , ("System.FFI.prim__free", "freePtr")
  -- System
  , ("System.prim__exit", "exit")
  , ("System.prim__getArgCount", "argCount")
  , ("System.prim__getArg", "getArg")
  , ("System.prim__getEnv", "getEnv")
  , ("System.prim__getEnvPair", "getEnvPair")
  , ("System.prim__setEnv", "setEnv")
  , ("System.prim__unsetEnv", "unsetEnv")
  , ("System.prim__time", "unixTime")
  , ("System.prim__getPID", "getPID")
  , ("System.Info.prim__getNProcessors", "nProcessors")
  , ("System.Term.prim__setupTerm", "termSetup")
  , ("System.Term.prim__getTermCols", "termZero")
  , ("System.Term.prim__getTermLines", "termZero")
  , ("System.Errno.prim__getErrno", "getErrno")
  , ("System.Errno.prim__strerror", "strerror")
  -- System.File
  , ("System.File.Handle.prim__open", "openFile")
  , ("System.File.Handle.prim__close", "closeFile")
  , ("System.File.ReadWrite.prim__seekLine", "seekLine")
  , ("System.File.ReadWrite.prim__readLine", "readLine")
  , ("System.File.ReadWrite.prim__readChars", "readChars")
  , ("System.File.ReadWrite.prim__readChar", "readChar")
  , ("System.File.ReadWrite.prim__writeLine", "writeLine")
  , ("System.File.ReadWrite.prim__eof", "fileEOF")
  , ("System.File.ReadWrite.prim__removeFile", "removeFile")
  , ("System.File.Error.prim__error", "fileError")
  , ("System.File.Error.prim__fileErrno", "fileErrno")
  , ("System.File.Virtual.prim__stdin", "stdinFile")
  , ("System.File.Virtual.prim__stdout", "stdoutFile")
  , ("System.File.Virtual.prim__stderr", "stderrFile")
  , ("System.File.Meta.prim__fileSize", "fileSize")
  , ("System.File.Meta.prim__fPoll", "fileSize")
  , ("System.File.Meta.prim__fileIsTTY", "fileIsTTY")
  , ("System.File.Process.prim__flush", "flushFile")
  -- Data.Buffer (bufSet[w] / bufGetU[w] / bufGetS[w]: w-byte integers)
  , ("Data.Buffer.prim__newBuffer", "newBuffer")
  , ("Data.Buffer.prim__bufferSize", "bufferSize")
  , ("Data.Buffer.prim__setByte", "bufSet[1]")
  , ("Data.Buffer.prim__getByte", "bufGetU[1]")
  , ("Data.Buffer.prim__setBits8", "bufSet[1]")
  , ("Data.Buffer.prim__getBits8", "bufGetU[1]")
  , ("Data.Buffer.prim__setBits16", "bufSet[2]")
  , ("Data.Buffer.prim__getBits16", "bufGetU[2]")
  , ("Data.Buffer.prim__setBits32", "bufSet[4]")
  , ("Data.Buffer.prim__getBits32", "bufGetU[4]")
  , ("Data.Buffer.prim__setBits64", "bufSet[8]")
  , ("Data.Buffer.prim__getBits64", "bufGetU[8]")
  , ("Data.Buffer.prim__setInt8", "bufSet[1]")
  , ("Data.Buffer.prim__getInt8", "bufGetS[1]")
  , ("Data.Buffer.prim__setInt16", "bufSet[2]")
  , ("Data.Buffer.prim__getInt16", "bufGetS[2]")
  , ("Data.Buffer.prim__setInt32", "bufSet[4]")
  , ("Data.Buffer.prim__getInt32", "bufGetS[4]")
  , ("Data.Buffer.prim__setInt64", "bufSet[8]")
  , ("Data.Buffer.prim__getInt64", "bufGetS[8]")
  , ("Data.Buffer.prim__setInt", "bufSet[8]")
  , ("Data.Buffer.prim__getInt", "bufGetS[8]")
  , ("Data.Buffer.prim__setDouble", "bufSetDouble")
  , ("Data.Buffer.prim__getDouble", "bufGetDouble")
  , ("Data.Buffer.stringByteLength", "stringByteLength")
  , ("Data.Buffer.prim__setString", "bufSetString")
  , ("Data.Buffer.prim__getString", "bufGetString")
  , ("Data.Buffer.prim__copyData", "bufCopy")
  , ("System.File.Buffer.prim__readBufferData", "readBufferData")
  , ("System.File.Buffer.prim__writeBufferData", "writeBufferData")
  -- processes: the platform's shell (cmd.exe on Windows)
  , ("System.prim__system", "system")
  , ("System.File.Process.prim__popen", "popen")
  , ("System.File.Process.prim__pclose", "pclose")
  , ("System.File.Process.prim__popen2", "popen2")
  , ("System.File.Process.prim__popen2ChildPid", "popen2ChildPid")
  , ("System.File.Process.prim__popen2ChildHandler", "popen2ChildHandler")
  , ("System.File.Process.prim__popen2FileIn", "popen2FileIn")
  , ("System.File.Process.prim__popen2FileOut", "popen2FileOut")
  , ("System.File.Process.prim__popen2WaitByPid", "popen2WaitByPid")
  , ("System.File.Process.prim__popen2WaitByHandler", "popen2WaitByHandler")
  -- System.Directory
  , ("System.Directory.prim__currentDir", "currentDir")
  , ("System.Directory.prim__changeDir", "changeDir")
  , ("System.Directory.prim__createDir", "createDir")
  , ("System.Directory.prim__openDir", "openDir")
  , ("System.Directory.prim__closeDir", "closeDir")
  , ("System.Directory.prim__removeDir", "removeDir")
  , ("System.Directory.prim__dirEntry", "dirEntry")
  -- System.Clock (scheme-only foreigns)
  , ("System.Clock.prim__clockTimeMonotonic", "clockMonotonic")
  , ("System.Clock.prim__clockTimeUtc", "clockUtc")
  , ("System.Clock.prim__clockTimeProcess", "clockCpu")
  , ("System.Clock.prim__clockTimeThread", "clockCpu")
  , ("System.Clock.prim__clockTimeGcCpu", "clockZero")
  , ("System.Clock.prim__clockTimeGcReal", "clockZero")
  , ("System.Clock.prim__osClockValid", "clockValid")
  , ("System.Clock.prim__osClockSecond", "clockSecond")
  , ("System.Clock.prim__osClockNanosecond", "clockNanosecond")
  ] ++ concurrencyTable

export
lookupForeign : Name -> Maybe String
lookupForeign n = map rt (lookup (nameStr n) foreignTable)

export
lookupCpsForeign : Name -> Maybe String
lookupCpsForeign n = map rt (lookup (nameStr n) cpsForeignTable)

||| Does this name belong to the concurrency support? A foreign definition
||| only reaches the backend when it is reachable, so finding one of these
||| among a program's definitions means the program really uses threads --
||| which is what decides whether effects need a yield check (see `step` in
||| the runtime and emitForeign in Emit.idr).
export
isConcurrencyForeign : Name -> Bool
isConcurrencyForeign n
    = let s = nameStr n in
      (isJust (lookup s concurrencyTable) || isJust (lookup s cpsForeignTable))
        && not (isJust (lookup s blockingTable))

||| The function named by a `wolfram:` spec, e.g. "wolfram:StringLength".
export
wolframSpec : List String -> Maybe String
wolframSpec specs = choiceMap spec specs
  where
    spec : String -> Maybe String
    spec s = let (cc, rest) = break (== ':') s in
             if trim cc == "wolfram"
                then Just (trim (substr 1 (length rest) rest))
                else Nothing
