(defmodule main
  (export (main 0)))

(defun main ()
  (let ((steps (walk 0)))
    (maze:turn-left)
    (greet "maze")))

(defun walk (count)
  (if (maze:can-move?)
    (progn (maze:move) (walk (+ count 1)))
    count))

(defun greet (name) (++ "Hello, " name))
