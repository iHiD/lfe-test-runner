(defmodule main
  (export (main 0)))

(defun main ()
  (io:format "Starting~n")
  (walk)
  (maze:turn-left)
  (io:format "Finished~n"))

(defun walk ()
  (if (maze:can-move?)
    (progn
      (maze:move)
      (walk))
    'ok))
