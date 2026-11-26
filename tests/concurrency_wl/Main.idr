module Main

import System.Concurrency

-- The concurrency corners where chez is wrong, so they cannot be diffed
-- against it (golden test instead). Self-checking: every line is True.
--
--  * channelGetNonBlocking and channelGetWithTimeout return '() and
--    (box v) on chez, not Idris's Nothing/Just representation -- they are
--    broken there, and both are declared `partial`.
--  * a recursive mutex: documented by System.Concurrency, so worth pinning.
--  * getThreadData before setThreadData gives #f on chez, typed as the
--    caller's `a`; we crash instead, so only the set-then-get path is here.
--  * a timeout with no other thread runnable: fires rather than deadlocking.

main : IO ()
main
    = do ch <- makeChannel {a = Nat}

         -- nothing in the channel yet
         e <- channelGetNonBlocking ch
         printLn (e == Nothing)

         -- and now there is
         channelPut ch 7
         j <- channelGetNonBlocking ch
         printLn (j == Just 7)

         -- a timeout with nothing to wait for and no other thread
         t <- channelGetWithTimeout ch 10
         printLn (t == Nothing)

         -- a value already waiting beats the timeout
         channelPut ch 9
         t2 <- channelGetWithTimeout ch 10
         printLn (t2 == Just 9)

         -- recursive acquire needs as many releases
         m <- makeMutex
         mutexAcquire m
         mutexAcquire m
         mutexRelease m
         mutexRelease m
         putStrLn "recursive mutex: True"

         -- thread-local data, set then read
         setThreadData (the Nat 42)
         d <- getThreadData Nat
         printLn (d == 42)
