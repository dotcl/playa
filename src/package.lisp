;;;; package.lisp — player package definition + require of contrib for define-class.
;;;;
;;;; The dotcl host (player.exe) calls DotclHost.Call("PLAYA:RUN-PLAYA"), and the Lisp side
;;;; launches Avalonia's AppBuilder. The UI/logic is all Lisp, playback is LibVLCSharp.

(defpackage :playa
  (:use :cl)
  (:export :run-playa))
(in-package :playa)

;;; For define-class (which emits a subclass of Avalonia.Application).
;;; Also applied at compile-toplevel to handle concatenate-source-op's concatenated compilation.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :dotnet-class))
