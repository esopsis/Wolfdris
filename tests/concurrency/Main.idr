module Main

import Data.IORef
import System.Concurrency

-- Threads: fork, channels both ways, threadWait, and a busy-wait that only
-- makes progress if effects are yield points.
--
-- Deterministic on purpose: every handoff goes through a channel, so the
-- output is the same on chez's real OS threads and on Wolfdris's
-- interleaved green threads, and the test can be diffed against chez.

-- Squares what it is sent, until it is sent 0.
worker : Channel Nat -> Channel Nat -> IO ()
worker inp out
    = do n <- channelGet inp
         case n of
           0 => channelPut out 0
           _ => do channelPut out (n * n)
                   worker inp out

-- Spins on an IORef another thread writes. With no yield at the effects
-- this never sees the write and the scheduler would deadlock.
spin : IORef Bool -> IO ()
spin r
    = do True <- readIORef r
           | False => spin r
         pure ()

main : IO ()
main
    = do inp <- makeChannel
         out <- makeChannel
         _ <- fork (worker inp out)
         for_ [1, 2, 3] $ \n =>
           do channelPut inp n
              r <- channelGet out
              putStrLn ("sq " ++ show n ++ " = " ++ show r)
         channelPut inp 0
         z <- channelGet out
         putStrLn ("stopped: " ++ show z)

         -- a put with no reader waiting, read back afterwards
         ch <- makeChannel
         channelPut ch "buffered"
         putStrLn !(channelGet ch)

         -- join
         t <- fork (putStrLn "child ran")
         threadWait t
         putStrLn "joined"

         -- the busy-wait
         flag <- newIORef False
         _ <- fork (writeIORef flag True)
         spin flag
         putStrLn "flag seen"

         -- a mutex guarding a counter two threads bump
         m <- makeMutex
         ctr <- newIORef Z
         bumped <- makeChannel
         for_ [1, 2] $ \_ => ignore $ fork $
           do for_ [1 .. the Nat 50] $ \_ =>
                do mutexAcquire m
                   n <- readIORef ctr
                   writeIORef ctr (n + 1)
                   mutexRelease m
              channelPut bumped ()
         _ <- channelGet bumped
         _ <- channelGet bumped
         putStrLn ("counter: " ++ show !(readIORef ctr))

         -- a semaphore the other thread posts
         sem <- makeSemaphore 0
         _ <- fork (do putStrLn "posting"; semaphorePost sem)
         semaphoreWait sem
         putStrLn "semaphore passed"

         -- a condition variable, guarded by its mutex
         cm <- makeMutex
         cv <- makeCondition
         ready <- newIORef False
         _ <- fork $ do mutexAcquire cm
                        writeIORef ready True
                        conditionSignal cv
                        mutexRelease cm
         mutexAcquire cm
         seen <- readIORef ready
         when (not seen) (conditionWait cv cm)
         mutexRelease cm
         putStrLn "condition passed"

         -- a barrier, one round (chez's never resets, so only one)
         bar <- makeBarrier 2
         past <- makeChannel
         _ <- fork (do barrierWait bar; channelPut past "child past barrier")
         barrierWait bar
         putStrLn !(channelGet past)

         -- ids: the values differ between backends, the distinctness doesn't
         mine <- getThreadId
         ids <- makeChannel
         _ <- fork (do i <- getThreadId; channelPut ids i)
         theirs <- channelGet ids
         putStrLn ("thread ids differ: " ++ show (mine /= theirs))
