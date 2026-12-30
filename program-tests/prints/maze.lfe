;; Each function has a twin that ends in -at and takes the line of the call.
(defmodule maze
  (export all))

(defun move () (move-at 0))
(defun move-at (line) (interop:exec "move" line (list) 'none))

(defun turn-left () (turn-left-at 0))
(defun turn-left-at (line) (interop:exec "turn_left" line (list) 'none))

(defun can-move? () (can-move?-at 0))
(defun can-move?-at (line) (interop:exec "can_move" line (list) 'boolean))
