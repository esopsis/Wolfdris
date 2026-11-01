module Main

import Data.Buffer
import Data.List
import System.File

-- Byte buffers: every typed get/set at its extremes, shown as raw bytes
-- (so endianness and two's complement are compared with chez), doubles
-- including subnormals and infinities, UTF-8 strings, overlapping copies,
-- and binary files that aren't valid UTF-8.

dump : Buffer -> IO ()
dump b = printLn !(bufferData' b)

bytesAt : Buffer -> Int -> Int -> IO (List Bits8)
bytesAt b k n = traverse (getBits8 b) (take (cast n) [k ..])

doubles : List Double
doubles = [94.42, -0.5, 1.0e308, 5.0e-324, 2.2250738585072014e-308, 0.1, -100.00009,
           1.0 / 0.0, -1.0 / 0.0]

main : IO ()
main = do
  Just b <- newBuffer 52
    | Nothing => putStrLn "no buffer"
  printLn !(rawSize b)

  -- integers at their extremes
  setBits8 b 0 255
  setBits16 b 1 65535
  setBits32 b 3 4294967295
  setBits64 b 7 18446744073709551615
  setInt8 b 15 (-128)
  setInt16 b 16 (-32768)
  setInt32 b 18 (-2147483648)
  setInt64 b 22 (-9223372036854775808)
  setInt b 30 (-2)
  setBits16 b 38 258
  setInt32 b 40 16909060
  setInt b 44 7
  dump b
  putStrLn $ show !(getBits8 b 0) ++ " " ++ show !(getBits16 b 1) ++ " "
    ++ show !(getBits32 b 3) ++ " " ++ show !(getBits64 b 7)
  putStrLn $ show !(getInt8 b 15) ++ " " ++ show !(getInt16 b 16) ++ " "
    ++ show !(getInt32 b 18) ++ " " ++ show !(getInt64 b 22)
  putStrLn $ show !(getInt b 30) ++ " " ++ show !(getBits16 b 38) ++ " "
    ++ show !(getInt32 b 40) ++ " " ++ show !(getInt8 b 0) ++ " " ++ show !(getBits8 b 15)

  -- doubles, as bytes and back
  for_ doubles $ \d => do
    setDouble b 0 d
    putStrLn $ show d ++ " " ++ show !(bytesAt b 0 8) ++ " " ++ show !(getDouble b 0)
  setDouble b 0 (0.0 / 0.0)
  putStrLn $ "nan " ++ show !(getDouble b 0)

  -- strings as UTF-8
  let s = "a\x3b1\x2603\x1f389 ok"
  putStrLn $ show (stringByteLength s) ++ " bytes, " ++ show (length s) ++ " characters"
  setString b 0 s
  printLn !(bytesAt b 0 (stringByteLength s))
  printLn !(getString b 0 (stringByteLength s))
  printLn !(getString b 0 3)
  printLn !(getString b 0 0)

  -- copies, overlapping both ways
  Just c <- newBuffer 10
    | Nothing => putStrLn "no buffer"
  for_ [0 .. 9] $ \i => setBits8 c i (cast (i * 10))
  copyData c 0 6 c 2
  dump c
  copyData c 4 6 c 1
  dump c
  Just r <- resizeBuffer c 4
    | Nothing => putStrLn "no resize"
  dump r
  Just cc <- concatBuffers [c, r]
    | Nothing => putStrLn "no concat"
  dump cc
  Just (x, y) <- splitBuffer c 3
    | Nothing => putStrLn "no split"
  dump x
  dump y

  -- a binary file that isn't valid UTF-8
  Just f <- newBuffer 6
    | Nothing => putStrLn "no buffer"
  for_ (zip [0 .. 5] [255, 0, 195, 40, 10, 65]) $ \(i, v) => setBits8 f i v
  Right () <- writeBufferToFile "buffers_tmp.bin" f 6
    | Left (err, _) => printLn err
  Right g <- createBufferFromFile "buffers_tmp.bin"
    | Left err => printLn err
  dump g
  printLn !(getString g 0 6)
  Right () <- copyFile "buffers_tmp.bin" "buffers_tmp2.bin"
    | Left (err, _) => printLn err
  Right g2 <- createBufferFromFile "buffers_tmp2.bin"
    | Left err => printLn err
  dump g2
  Right h <- openFile "buffers_tmp.bin" Read
    | Left err => printLn err
  printLn !(fileSize h)
  closeFile h
  ignore $ removeFile "buffers_tmp.bin"
  ignore $ removeFile "buffers_tmp2.bin"
  putStrLn "done"
