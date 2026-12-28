(defmodule main
  (export (main 0)))

(defun main ()
  (maze:move)
  (let ((steps (count 3)))
    (io:format "~p~n" (list steps))))

(defun count (n)
  (let ((steps (check n)))
    (+ steps 1)))

(defun check (n)
  (let (((tuple 'ok steps) (tuple n n)))
    steps))
