(defmodule interop
  (export (connect 0) (exec 3) (exec 4)))

(defun exec (name line args)
  (exec name line args 'string))

(defun exec (name line args returns)
  (let ((call (lists:join "\t" (list* (text name) (integer_to_list line) (lists:map #'text/1 args))))
        (ref (make_ref)))
    (! (server) (tuple (self) ref (list call "\n")))
    (receive
      ((tuple reply-ref value) (when (=:= reply-ref ref))
       (convert returns value)))))

(defun text
  ((value) (when (is_binary value)) value)
  ((value) (when (is_atom value)) (atom_to_list value))
  ((value) (when (is_integer value)) (integer_to_list value))
  ((value) (when (is_float value)) (io_lib:format "~p" (list value)))
  ((value) (unicode:characters_to_binary value)))

(defun convert
  (('none _) 'ok)
  (('boolean value) (=:= value #"true"))
  (('number value) (binary_to_integer value))
  ((_ value) (unicode:characters_to_list value)))

;; Opens the pipes and sends program_started, if no call has done so yet.
;; A runner that sends its own events on the calls pipe calls this before main:main/0,
;; so that program_started comes first. It returns once program_started has its reply.
(defun connect ()
  (let ((ref (make_ref)))
    (! (server) (tuple (self) ref 'connect))
    (receive
      ((tuple reply-ref 'ok) (when (=:= reply-ref ref))
       'ok))))

;; One process holds both pipes, because only the process that opens a raw file can use it.
;; LFE runs no code before main:main/0, so the first call or connect/0 starts that process.
(defun server ()
  (case (whereis 'interop)
    ('undefined
     (let ((pid (spawn (lambda () (open)))))
       (try
         (progn
           (register 'interop pid)
           (! pid 'start)
           pid)
         (catch
           ((tuple 'error 'badarg _)
            (exit pid 'kill)
            (server))))))
    (pid pid)))

(defun open ()
  (receive ('start 'ok))
  (let* (((tuple 'ok calls) (file:open (os:getenv "INTEROP_CALLS") '(write raw)))
         ((tuple 'ok replies) (file:open (os:getenv "INTEROP_REPLIES") '(read raw binary))))
    (request calls replies "program_started\t0\n")
    (serve calls replies)))

(defun serve (calls replies)
  (receive
    ((tuple from ref 'connect)
     (! from (tuple ref 'ok)))
    ((tuple from ref call)
     (! from (tuple ref (request calls replies call)))))
  (serve calls replies))

(defun request (calls replies call)
  (let (('ok (file:write calls call)))
    (case (binary:split (read-line replies #"") #"\t")
      ((list #"ok" value) value)
      ((list #"ok") #"")
      ((cons #"done" _) (halt 0))
      (_ (halt 1)))))

;; Erlang's line readers wait for a full buffer or the end of the file, so they would never return a reply.
(defun read-line (replies line)
  (case (file:read replies 1)
    ((tuple 'ok #"\n") line)
    ((tuple 'ok byte) (read-line replies (binary (line binary) (byte binary))))
    (_ line)))
