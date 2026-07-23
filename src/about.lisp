;;;; about.lisp — the About and Key list dialogs, plus playa's own build metadata.
;;;;
;;;; Split out of app.lisp. %show-dialog / %about-text are the small dialog helpers
;;;; both windows share; *version* / *copyright* / *license* are read once at load
;;;; from the binary and the asd rather than restated in the UI.
(in-package :playa)

(defun %open-url (url)
  (ignore-errors
    (let ((psi (dotnet:new "System.Diagnostics.ProcessStartInfo")))
      (dotnet:invoke psi "set_FileName" url)
      (dotnet:invoke psi "set_UseShellExecute" t)
      (dotnet:static "System.Diagnostics.Process" "Start" psi))))

(defun %asm-version (name)
  "ProductVersion of assembly NAME (= NuGet version). Strips a trailing +commit."
  (ignore-errors
    (let* ((asm (dotnet:static "System.Reflection.Assembly" "Load" name))
           (loc (dotnet:invoke asm "get_Location")))
      (when (and loc (plusp (length loc)))
        (let ((pv (dotnet:invoke (dotnet:static "System.Diagnostics.FileVersionInfo" "GetVersionInfo" loc)
                                 "get_ProductVersion")))
          (when (and pv (plusp (length pv))) (subseq pv 0 (or (position #\+ pv) (length pv)))))))))

(defun %asm-copyright (name)
  "LegalCopyright of assembly NAME (csproj <Copyright>), or NIL if absent/empty."
  (ignore-errors
    (let* ((asm (dotnet:static "System.Reflection.Assembly" "Load" name))
           (loc (dotnet:invoke asm "get_Location")))
      (when (and loc (plusp (length loc)))
        (let ((cr (dotnet:invoke (dotnet:static "System.Diagnostics.FileVersionInfo" "GetVersionInfo" loc)
                                 "get_LegalCopyright")))
          (when (and cr (plusp (length (string-trim " " cr)))) (string-trim " " cr)))))))

;;; playa's own metadata, read from its binary (csproj <Version>/<Copyright>) rather than
;;; duplicated here — except the license, which has no FileVersionInfo field and lives in
;;; playa.asd (:license). Fallbacks cover an unstamped/dev binary.
(defparameter *version*
  (or (%asm-version "playa")
      (ignore-errors (asdf:component-version (asdf:find-system "playa")))
      "0.1"))
(defparameter *copyright*
  (or (%asm-copyright "playa") "Copyright © 2026 SANO Masatoshi"))
(defparameter *license*
  (or (ignore-errors (asdf:system-license (asdf:find-system "playa"))) "MIT"))

(defparameter *about-deps* '("DotCL.Runtime" "Avalonia" "LibVLCSharp" "NAudio")
  "Main libraries whose versions are shown in About (versions obtained from binaries via reflection).")

(defun %about-text (s &optional bold size)
  (let ((tb (dotnet:new "Avalonia.Controls.TextBlock")))
    (dotnet:invoke tb "set_Text" s)
    (dotnet:invoke tb "set_Foreground" (brush "Gainsboro"))
    (when bold (dotnet:invoke tb "set_FontWeight" (dotnet:static "Avalonia.Media.FontWeight" "Bold")))
    (when size (dotnet:invoke tb "set_FontSize" (coerce size 'double-float)))
    tb))

(defun %show-dialog (title build-children &optional (w 380d0))
  "Create a small window titled `title`, build its contents with build-children (passed the stack's Children), and show it."
  (let* ((win (dotnet:new "Avalonia.Controls.Window"))
         (scroll (dotnet:new "Avalonia.Controls.ScrollViewer"))
         (root (dotnet:new "Avalonia.Controls.StackPanel")))
    (dotnet:invoke root "set_Margin" (thickness 16))
    (dotnet:invoke root "set_Spacing" 4d0)
    (funcall build-children (dotnet:invoke root "get_Children"))
    (let ((close (dotnet:new "Avalonia.Controls.Button")))
      (dotnet:invoke close "set_Content" "Close")
      (dotnet:invoke close "set_HorizontalAlignment" (halign "Right"))
      (dotnet:invoke close "set_Margin" (dotnet:new "Avalonia.Thickness" 0d0 12d0 0d0 0d0))
      (dotnet:add-event close "Click" (lambda (s e) (declare (ignore s e)) (dotnet:invoke win "Close")))
      (dotnet:invoke (dotnet:invoke root "get_Children") "Add" close))
    (dotnet:invoke scroll "set_Content" root)
    (dotnet:invoke win "set_Title" title)
    (dotnet:invoke win "set_Width" w)
    (dotnet:invoke win "set_Height" 460d0)
    (dotnet:invoke win "set_WindowStartupLocation"
                   (dotnet:static "Avalonia.Controls.WindowStartupLocation" (if *window* "CenterOwner" "CenterScreen")))
    (dotnet:invoke win "set_Content" scroll)
    (if *window* (dotnet:invoke win "ShowDialog" *window*) (dotnet:invoke win "Show"))))

(defun %about ()
  (%show-dialog "About playa"
    (lambda (c)
      (dotnet:invoke c "Add" (%about-text "playa" t 20))
      (dotnet:invoke c "Add" (%about-text (format nil "Version ~a" *version*)))
      (dotnet:invoke c "Add" (%about-text "A split-tile video/music player built with dotcl + Avalonia + LibVLCSharp"))
      (dotnet:invoke c "Add" (%about-text *copyright*))
      (dotnet:invoke c "Add" (%about-text (format nil "License: ~a" *license*)))
      (let ((gh (dotnet:new "Avalonia.Controls.Button")))
        (dotnet:invoke gh "set_Content" "GitHub")
        (dotnet:invoke gh "set_HorizontalAlignment" (halign "Left"))
        (dotnet:add-event gh "Click" (lambda (s e) (declare (ignore s e)) (%open-url "https://github.com/snmsts/playa")))
        (dotnet:invoke c "Add" gh))
      (dotnet:invoke c "Add" (%about-text "Libraries" t 12))
      (dolist (d *about-deps*)
        (let ((v (%asm-version d)))
          (when v (dotnet:invoke c "Add" (%about-text (format nil "  ~a  ~a" d v))))))
      ;; Native libvlc version (the bundled/loaded engine, distinct from LibVLCSharp's assembly version).
      (let ((v (%libvlc-version)))
        (when v (dotnet:invoke c "Add" (%about-text (format nil "  libvlc  ~a" v))))))))

(defun %show-keylist ()
  (%show-dialog "Key list"
    (lambda (c)
      (dotnet:invoke c "Add" (%about-text "Key bindings" t 14))
      (dolist (cmd *commands*)
        (dotnet:invoke c "Add" (%about-text (format nil "  ~a~20T~a" (or (%cmd-key cmd) "(none)") (second cmd)))))
      (dotnet:invoke c "Add" (%about-text "  [number]g           Jump to time (e.g. 3230 g = 32:30)")))))
