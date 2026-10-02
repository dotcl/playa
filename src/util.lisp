;;;; util.lisp — Global special variables and small helpers.
(in-package :playa)

;;; --- Global state (split tree / selected pane / host / LibVLC) ----------------
(defvar *libvlc* nil          "The single LibVLCSharp.Shared.LibVLC instance (parent of all MediaPlayers).")
(defvar *root* nil            "Root of the split tree. Leaf=pane struct / Split=(:split orient child...).")
(defvar *panes* nil           "All current panes (= the leaves of *root*). Updated by %rebuild.")
(defvar *selected-pane* nil   "The pane being operated on (focus).")
(defvar *host* nil            "Border (window center) whose Child is the split tree's control.")
(defvar *window* nil          "Main Window (used for fullscreen toggle etc.).")
(defvar *pending-open* nil    "Files from a macOS file-activation that arrived before panes existed; flushed once the window opens.")
(defvar *menu-bar* nil        "Top menu bar (hidden in fullscreen).")
(defvar *all-paused* nil      "Toggle state for pausing all panes at once.")
(defvar *all-muted* nil       "Toggle state for muting all panes (reflected to volume on tick).")
(defvar *pending* ""          "vi-style numeric prefix (e.g. \"3230\" -> g seeks to 32:30).")
(defvar *pause-all-btn* nil)  ; Toolbar's pause-all button (for label updates)
(defvar *mute-all-btn* nil)   ; Toolbar's mute-all button
(defvar *recent* nil          "Recent files (newest first).")
(defvar *native-recent-menu* nil "\"Recent Files\" submenu (NativeMenu).")
(defparameter *recent-max* 15)
(defvar *debug* nil)
(defvar *open-mode* :append
  "Behavior when opening a file. :append=add to end of playlist (play if empty) / :play=add and play immediately.")

;;; Playlist row drag-reorder state (homegrown: pointer capture + row Bounds hit testing).
(defvar *pl-drag-pane* nil  "The pane being dragged (nil=not dragging).")
(defvar *pl-drag-from* -1   "Source index during drag.")
(defvar *pl-drag-x0* 0d0    "X at press time, overlay coordinates (baseline for click/drag detection).")
(defvar *pl-drag-y0* 0d0    "Y at press time, overlay coordinates (baseline for click/drag detection).")
(defvar *pl-drag-target* nil "Pane under the pointer while a Playlist row is dragged out of the list (nil=none).")
(defvar *pl-drag-moved* nil "Set to t once movement exceeds the threshold = drag confirmed.")
(defvar *pl-drag-row* nil   "The row control being dragged (for restoring semi-transparency).")
(defvar *pl-hl-index* -1    "Index of the row highlighted as the drop target (-1=none).")
(defvar *overlay* nil       "Transparent overlay Canvas on top of the window (drag ghost etc.).")
(defvar *pl-ghost* nil      "The drag ghost control following the cursor.")

;;; Automatically hide the controls (transport strip / selection frame / cursor) when idle.
(defvar *ui-hidden* nil     "State of hiding the controls due to idle.")
(defvar *idle-timer* nil    "DispatcherTimer for detecting idle.")
(defparameter *idle-ms* 3000 "Milliseconds of idle before hiding.")

(defvar *pl-focus* nil "Playlist focus (hjkl becomes cursor operation in the selected pane's list).")
(defvar *recent-focus* nil "Recent files panel focus (hjkl becomes cursor operation).")

;;; Single shared side panels (docked at window left, reflecting the selected pane / global recent).
;;; There is one of each for the whole window, not one per pane.
(defvar *pl-panel* nil       "Shared Playlist panel (Border).")
(defvar *pl-list* nil        "StackPanel holding the Playlist rows.")
(defvar *pl-repeat-btn* nil  "Playlist header Repeat button (reflects the selected pane).")
(defvar *pl-shuffle-btn* nil "Playlist header Shuffle button (reflects the selected pane).")
(defvar *recent-panel* nil   "Shared Recent Files panel (Border).")
(defvar *recent-list* nil    "StackPanel holding the Recent Files rows.")

;;; Cache of each track's length (ms). path -> ms. Filled by asynchronous parsing.
(defvar *dur-cache* (make-hash-table :test 'equal))
(defvar *dur-pending* (make-hash-table :test 'equal) "Set of paths with a parse request in flight (prevents duplicate requests).")
(defvar *dur-media* nil "Held to keep Media being parsed from being GC'd.")

;;; --- Logging (WinExe has no console, so write to a file in the home directory) ---------
(defun log-err (where e)
  (ignore-errors
    (with-open-file (s (concatenate 'string
                                    (dotnet:static "System.Environment" "GetFolderPath"
                                                   (dotnet:static "System.Environment+SpecialFolder" "UserProfile"))
                                    "/playa-error.log")
                       :direction :output :if-exists :append :if-does-not-exist :create)
      (format s "[~a] ~a~%" where e))))

;;; --- Post to the UI thread (worker/VLC thread -> UI) ------------------
(defun %ui-post (thunk)
  "Run thunk on the UI thread."
  (let ((act (dotnet:make-delegate "System.Action" thunk)))
    (dotnet:invoke (dotnet:static "Avalonia.Threading.Dispatcher" "UIThread")
                   "Post" act
                   (dotnet:static "Avalonia.Threading.DispatcherPriority" "Normal"))))

;;; --- File/string ---------------------------------------------------
(defun %file-exists (p) (and p (dotnet:static "System.IO.File" "Exists" p)))
(defun %dir-exists (p) (and p (dotnet:static "System.IO.Directory" "Exists" p)))
(defun %windows-p  () (dotnet:static "System.OperatingSystem" "IsWindows"))
(defun %linux-x11-p () (ignore-errors (dotnet:static "Playa.NativeVideoInputLinux" "IsX11Available")))
(defun %macos-p () (ignore-errors (dotnet:static "Playa.NativeVideoInputMac" "IsMacAvailable")))

;;; --- Config directory + s-expression state files -------------------------
;;; Every persisted file (prefs / session / keymap / recent / meta) goes through
;;; %read-state / %write-state, so the directory rule, the atomic write and the
;;; safe read live in exactly one place.

(defun %config-dir ()
  "Per-user config directory for playa, with a trailing separator.
Win=%APPDATA%\\playa\\, Linux=~/.config/playa/ (XDG): GetFolderPath(ApplicationData)
returns both correctly. Only on macOS does .NET return ~/.config, so steer to the
Mac-native ~/Library/Application Support (dotnet/runtime#40353)."
  (concatenate 'string
               (if (dotnet:static "System.OperatingSystem" "IsMacOS")
                   (concatenate 'string
                                (dotnet:static "System.Environment" "GetFolderPath"
                                               (dotnet:static "System.Environment+SpecialFolder" "UserProfile"))
                                "/Library/Application Support")
                   (dotnet:static "System.Environment" "GetFolderPath"
                                  (dotnet:static "System.Environment+SpecialFolder" "ApplicationData")))
               "/playa/"))

(defun %legacy-config-dir ()
  "Where the config used to live on macOS (GetFolderPath(ApplicationData) = ~/.config).
Reads fall back here so an existing install keeps its settings; writes never go here."
  (when (dotnet:static "System.OperatingSystem" "IsMacOS")
    (concatenate 'string
                 (dotnet:static "System.Environment" "GetFolderPath"
                                (dotnet:static "System.Environment+SpecialFolder" "ApplicationData"))
                 "/playa/")))

(defun %read-sexp-file (file)
  "Read one s-expression from FILE with *read-eval* disabled (a config file must never be
able to execute code via #.). nil if missing, empty or corrupt."
  (handler-case
      (when (%file-exists file)
        (with-open-file (s file :direction :input)
          (let ((*read-eval* nil)) (read s nil nil))))
    (error (e) (log-err (format nil "read ~a" file) e) nil)))

(defun %atomic-write (file data)
  "Write DATA to FILE as one s-expression, atomically: print to a temp file in the same
directory and rename over the target. A reader (another instance, or the next launch after
a crash mid-write) then never sees a half-written file and reset itself to defaults.
The PID in the temp name keeps concurrent instances from clobbering each other's temp."
  (handler-case
      (let* ((dir (dotnet:static "System.IO.Path" "GetDirectoryName" file))
             (tmp (concatenate 'string file "."
                               (princ-to-string (dotnet:static "System.Environment" "ProcessId"))
                               ".tmp")))
        (when (and dir (plusp (length dir)))
          (dotnet:static "System.IO.Directory" "CreateDirectory" dir))
        (unwind-protect
             (progn
               ;; with-standard-io-syntax: the file must not depend on the ambient
               ;; *print-base* / *package* / *print-readably* at write time.
               (with-open-file (s tmp :direction :output
                                      :if-exists :supersede :if-does-not-exist :create)
                 (with-standard-io-syntax (prin1 data s) (terpri s)))
               (dotnet:static "System.IO.File" "Move" tmp file t))   ; overwrite=t
          (when (%file-exists tmp)
            (ignore-errors (dotnet:static "System.IO.File" "Delete" tmp)))))
    (error (e) (log-err (format nil "write ~a" file) e))))

(defun %read-state (name)
  "Read the state file NAME (relative to %config-dir, e.g. \"prefs.lisp\"), falling back to
the legacy macOS location when the current one has no such file yet."
  (let ((cur (concatenate 'string (%config-dir) name)))
    (if (%file-exists cur)
        (%read-sexp-file cur)
        (let ((old (%legacy-config-dir)))
          (and old (%read-sexp-file (concatenate 'string old name)))))))

(defun %write-state (name data)
  "Write DATA to the state file NAME (relative to %config-dir)."
  (%atomic-write (concatenate 'string (%config-dir) name) data))

(defun %basename (path)
  "The file name part of PATH (directory stripped)."
  (let ((sep (max (or (position #\/ path :from-end t) -1)
                  (or (position #\\ path :from-end t) -1))))
    (if (>= sep 0) (subseq path (1+ sep)) path)))

(defun %ext (path)
  "The extension of PATH (lowercase, no dot). \"\" if none."
  (let ((dot (position #\. path :from-end t))
        (sep (max (or (position #\/ path :from-end t) -1)
                  (or (position #\\ path :from-end t) -1))))
    (if (and dot (> dot sep)) (string-downcase (subseq path (1+ dot))) "")))

;;; --- Quick Avalonia calls ------------------------------------------------
(defun %fmt-ms (ms)
  "Format milliseconds as m:ss."
  (let* ((s (floor (max 0 (or ms 0)) 1000))
         (m (floor s 60))
         (ss (mod s 60)))
    (format nil "~d:~2,'0d" m ss)))

(defparameter *video-exts*
  '("mp4" "mkv" "webm" "avi" "mov" "wmv" "flv" "m4v" "ts" "mpg" "mpeg" "m2ts")
  "Video extensions (lowercase).")
(defparameter *audio-exts*
  '("mp3" "flac" "wav" "m4a" "aac" "ogg" "opus" "wma")
  "Audio extensions (lowercase).")
(defparameter *media-exts* (append *video-exts* *audio-exts*)
  "Media extensions targeted by the dialog / folder import (lowercase).")

(defun %split-lines (s)
  "Split a newline-separated string into a list of lines (empty lines removed). The single-instance Pipe sends multiple paths joined by newlines."
  (let ((res nil) (start 0))
    (loop for nl = (position #\Newline s :start start)
          do (let ((part (subseq s start (or nl (length s)))))
               (when (plusp (length part)) (push part res)))
             (if nl (setf start (1+ nl)) (return (nreverse res))))))

(defun %dir-media-files (dir)
  "Return the media files directly under DIR, sorted by name."
  (ignore-errors
    (let ((arr (dotnet:static "System.IO.Directory" "GetFiles" dir)))
      (sort (loop for i below (dotnet:invoke arr "get_Length")
                  for f = (dotnet:invoke arr "GetValue" i)
                  when (member (%ext f) *media-exts* :test #'string=) collect f)
            #'string<))))

(defun brush (name) (dotnet:static "Avalonia.Media.Brushes" name))
(defun halign (n)   (dotnet:static "Avalonia.Layout.HorizontalAlignment" n))
(defun valign (n)   (dotnet:static "Avalonia.Layout.VerticalAlignment" n))
(defun thickness (u) (dotnet:new "Avalonia.Thickness" (coerce u 'double-float)))
