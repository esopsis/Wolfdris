module Main

import Data.String
import System
import System.Directory
import System.File
import System.Info

-- Processes in the platform's shell: system, run, popen both ways,
-- popen2, and a child seeing the program's environment and current
-- directory.
-- The three places where cmd and sh differ -- the null device, reading an
-- environment variable, and printing the working directory -- branch on
-- isWindows, and the not-found exit code is only checked for being nonzero
-- (cmd gives 1, sh 127). So one expected output serves both platforms.
-- Golden test: on Windows the program runs there while chez runs in WSL,
-- so the two shells would differ; on Linux both are /bin/sh.

main : IO ()
main = do
  putStrLn "before system"
  code <- System.system "echo from system"
  putStrLn $ "system exit: " ++ show code
  printLn !(System.system "exit 17")
  -- cmd gives 1 and sh 127, so only "it failed" is portable
  let devNull = if isWindows then "nul" else "/dev/null"
  printLn (!(System.system ("nosuchcommandxyz >" ++ devNull
                             ++ " 2>" ++ devNull)) /= 0)

  (out, c) <- System.run ("echo " ++ escapeArg "Hello, world")
  printLn (trim out, c)
  (out, c) <- run ["echo", "a&b|c"]
  printLn (trim out, c)
  printLn !(run ["exit", "17"])

  -- reading a pipe, a line and then the rest
  Right f <- popen "echo one&& echo two&& echo three" Read
    | Left err => printLn err
  Right l1 <- fGetLine f
    | Left err => printLn err
  Right rest <- fRead f
    | Left err => printLn err
  putStrLn $ "first: " ++ trim l1 ++ "; rest: " ++ show (map trim (lines rest))
  printLn !(pclose f)

  -- writing a pipe (its output appears at pclose)
  Right w <- popen "sort" WriteTruncate
    | Left err => printLn err
  ignore $ fPutStr w "pear\napple\nfig\n"
  printLn !(pclose w)

  -- both ways
  Right sp <- popen2 "cat && exit 4"
    | Left err => printLn err
  printLn (sp.pid > 0)
  ignore $ fPutStrLn sp.input "round trip"
  closeFile sp.input
  Right o <- fRead sp.output
    | Left err => printLn err
  putStr o
  printLn !(popen2Wait sp)

  -- the child sees our environment and current directory
  ignore $ setEnv "WOLFDRIS_TEST_VAR" "seen" True
  (v, _) <- System.run (if isWindows then "echo %WOLFDRIS_TEST_VAR%"
                                     else "echo $WOLFDRIS_TEST_VAR")
  printLn (trim v)
  Just here <- currentDir
    | Nothing => putStrLn "no current directory"
  True <- changeDir ".."
    | False => putStrLn "can't change directory"
  Just there <- currentDir
    | Nothing => putStrLn "no current directory"
  -- cmd's "cd" prints the directory; sh needs "pwd"
  (d, _) <- System.run (if isWindows then "cd" else "pwd")
  printLn (trim d == there, there /= here)
  ignore $ changeDir here
  putStrLn "done"
