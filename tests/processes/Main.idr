module Main

import Data.String
import System
import System.Directory
import System.File

-- Processes in the platform's shell (cmd.exe here, as for chez on
-- Windows): system, run, popen both ways, popen2, and a child seeing the
-- program's environment and current directory.
-- Golden test: the commands are cmd's, so the output differs from chez on
-- Linux.

main : IO ()
main = do
  putStrLn "before system"
  code <- System.system "echo from system"
  putStrLn $ "system exit: " ++ show code
  printLn !(System.system "exit 17")
  printLn !(System.system "nosuchcommandxyz >nul 2>nul")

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
  (v, _) <- System.run "echo %WOLFDRIS_TEST_VAR%"
  printLn (trim v)
  Just here <- currentDir
    | Nothing => putStrLn "no current directory"
  True <- changeDir ".."
    | False => putStrLn "can't change directory"
  Just there <- currentDir
    | Nothing => putStrLn "no current directory"
  (d, _) <- System.run "cd"
  printLn (trim d == there, there /= here)
  ignore $ changeDir here
  putStrLn "done"
