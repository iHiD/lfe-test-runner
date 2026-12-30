(defmodule main
  (export (main 0)))

(defmacro twice (e)
  `(progn ,e ,e))

(defun main ()
  (lists:foreach (lambda (x) (io:format "item ~p~n" (list x))) (list 1 2))
  (twice (io:put_chars "twice\n"))
  (maze:move)
  (say "done"))

(defun say (text) (io:format "~s~n" (list text)))
