;;;; command.lisp — the command table, the keymap, and key dispatch.
;;;;
;;;; Split out of app.lisp. *commands* is the single source for both the key
;;;; bindings and the Help key list, and %dispatch-key is the one entry point every
;;;; input source funnels into (Avalonia KeyDown on Windows, the native XI2 / CGEvent
;;;; hooks on Linux and macOS), so it belongs on its own rather than wedged between
;;;; the menu bar and the main window.
(in-package :playa)

;;; --- Global commands + key dispatch -----------------------------------
(defun %toggle-pause-all ()
  "Pause/resume all panes simultaneously."
  (setf *all-paused* (not *all-paused*))
  (dolist (pn *panes*) (ignore-errors (dotnet:invoke (pane-media-player pn) "SetPause" *all-paused*)))
  (ignore-errors (dotnet:invoke *pause-all-btn* "set_Content" (if *all-paused* "Play (all)" "Pause (all)"))))

(defun %toggle-mute-all ()
  "Mute/unmute all panes (keep the volume slider, feed 0 on tick)."
  (setf *all-muted* (not *all-muted*))
  (dolist (pn *panes*) (%apply-pane-volume pn))
  (ignore-errors (dotnet:invoke *mute-all-btn* "set_Content" (if *all-muted* "Unmute (all)" "Mute (all)"))))

(defun %toggle-fullscreen ()
  (ignore-errors
    (when *window*
      (let ((fs (string= (dotnet:invoke (dotnet:invoke *window* "get_WindowState") "ToString") "FullScreen")))
        (dotnet:invoke *window* "set_WindowState"
                       (dotnet:static "Avalonia.Controls.WindowState" (if fs "Normal" "FullScreen")))
        ;; Hide the menu bar in fullscreen.
        (ignore-errors (dotnet:invoke *menu-bar* "set_IsVisible" (and fs t)))))))

(defun %key-digit (key)
  "If the key name is a digit key, return the character (#\\0..#\\9). Handles \"D3\" and \"NumPad3\"."
  (cond ((and (= (length key) 2) (char= (char key 0) #\D) (char<= #\0 (char key 1) #\9)) (char key 1))
        ((and (>= (length key) 7) (string= (subseq key 0 6) "NumPad") (char<= #\0 (char key 6) #\9)) (char key 6))
        (t nil)))

(defun %show-pending ()
  "Show the numeric prefix being entered: burned on the video (OSD, for fullscreen / video panes)
   and mirrored in the window title (so it is visible for audio-only panes too). When empty, the
   title reverts to the active pane's file name via %update-window-title."
  (let ((pane *selected-pane*))
    (if (plusp (length *pending*))
        (progn
          (when pane (%pane-osd pane (concatenate 'string "⌖ " *pending*) 3000))
          (ignore-errors (when *window*
                           (dotnet:invoke *window* "set_Title" (concatenate 'string "⌖ " *pending*)))))
        (%update-window-title))))

;;; --- Command table + keymap (key-configurable) ----------------
;;; Each command = (id label function default-key). The function takes no args and acts on *selected-pane*.
(defun %sel () *selected-pane*)

;;; Whether list focus is active (a panel is shown in the selected pane). Used to switch the hjkl context.
(defun %pl-active ()
  (and *pl-focus* (%sel)
       (ignore-errors (dotnet:invoke *pl-panel* "get_IsVisible")) t))
(defun %rc-active ()
  (and *recent-focus* (%sel)
       (ignore-errors (dotnet:invoke *recent-panel* "get_IsVisible")) t))
(defparameter *commands*
  (list
   (list :play-pause "Play / Pause" (lambda () (when (%sel) (%pane-toggle (%sel)))) "Space")
   (list :pause-all  "Pause all / Resume"   #'%toggle-pause-all "Shift+Space")
   ;; hjkl are directional keys whose meaning changes by context: normally = seek/volume, while a list is focused = cursor movement.
   (list :seek-back  "← Back / Exit list (default 10s, prefix=sec)"
         (lambda () (cond ((%pl-active) (setf *pl-focus* nil) (%refresh-playlist (%sel)))
                          ((%rc-active) (setf *recent-focus* nil) (%refresh-recent-list (%sel)))
                          ((%sel) (%pane-seek-rel (%sel) (- (or (%take-count) 10)))))) "H")
   (list :seek-fwd   "→ Forward / Select in list (default 10s, prefix=sec)"
         (lambda () (cond ((%pl-active) (%playlist-jump (%sel) (pane-pl-cursor (%sel))))
                          ((%rc-active) (%recent-open (%sel) (pane-recent-cursor (%sel))))
                          ((%sel) (%pane-seek-rel (%sel) (or (%take-count) 10))))) "L")
   (list :vol-up     "↑ Volume+ / Move up in list (prefix=that value)"
         (lambda () (cond ((%pl-active) (%pl-cursor-move (%sel) -1))
                          ((%rc-active) (%recent-cursor-move (%sel) -1))
                          ((%sel) (let ((n (%take-count))) (if n (%pane-vol-set (%sel) n) (%pane-vol-rel (%sel) 5)))))) "K")
   (list :vol-down   "↓ Volume- / Move down in list (prefix=that value)"
         (lambda () (cond ((%pl-active) (%pl-cursor-move (%sel) 1))
                          ((%rc-active) (%recent-cursor-move (%sel) 1))
                          ((%sel) (let ((n (%take-count))) (if n (%pane-vol-set (%sel) n) (%pane-vol-rel (%sel) -5)))))) "J")
   ;; Playback speed: D = faster (+10%), Shift+D = slower (-10%); a numeric prefix sets an absolute
   ;; percent (100 D = normal, 50 D = half, 200 D = double). Shown as an OSD %, persisted per pane and
   ;; reapplied across track changes.
   (list :speed-up   "Speed +10% (prefix=set %, e.g. 100 D)"
         (lambda () (when (%sel) (let ((n (%take-count)))
                                   (if n (%pane-rate-set (%sel) n) (%pane-rate-rel (%sel) 1))))) "D")
   (list :speed-down "Speed -10%"   (lambda () (when (%sel) (%pane-rate-rel (%sel) -1))) "Shift+D")
   (list :next-track "Next"          (lambda () (when (%sel) (pane-advance (%sel)))) "N")
   (list :prev-track "Previous"          (lambda () (when (%sel) (%pane-prev (%sel)))) "P")
   (list :mute       "Mute"        (lambda () (when (%sel) (%pane-mute-toggle (%sel)))) "M")
   (list :compress   "Compressor (even out loudness)" (lambda () (when (%sel) (%pane-compress-toggle (%sel)))) "C")
   (list :denoise    "Noise filter: off / low cut / RNNoise" (lambda () (when (%sel) (%pane-denoise-toggle (%sel)))) "Shift+C")
   (list :mute-all   "Mute all"      #'%toggle-mute-all "Shift+M")
   (list :ab-repeat  "A-B Repeat"    (lambda () (when (%sel) (%pane-ab-cycle (%sel)))) "R")
   (list :shuffle    "Shuffle"
         (lambda () (when (%sel)
                      (%toggle-shuffle (%sel))
                      (%pane-osd (%sel) (if (pane-shuffle (%sel)) "Shuffle On" "Shuffle Off")))) "Z")
   ;; Scenes: per-file bookmarks persisted by content id (survive rename/move). See meta.lisp.
   (list :scene-mark  "Scene: Mark here"  (lambda () (when (%sel) (%scene-mark (%sel)))) "B")
   (list :scene-range "Scene: Mark range (start / end)"
         (lambda () (when (%sel) (%scene-mark-range (%sel)))) "Shift+B")
   (list :scene-next  "Scene: Next (prefix=jump to #n)"
         (lambda () (when (%sel) (%scene-jump (%sel) (or (%take-count) :next)))) "E")
   (list :scene-prev  "Scene: Previous" (lambda () (when (%sel) (%scene-jump (%sel) :prev))) "Shift+E")
   (list :scene-del   "Scene: Delete nearest"
         (lambda () (when (%sel) (%scene-remove-nearest (%sel)))) "Control+B")
   (list :fullscreen "Fullscreen"          #'%toggle-fullscreen "F")
   (list :playlist   "Playlist"    (lambda () (when (%sel) (%toggle-playlist (%sel)))) "O")
   (list :recent     "Recent Files" (lambda () (when (%sel) (%toggle-recent (%sel)))) "Shift+O")
   ;; Commands that work only while a list is focused (do nothing otherwise).
   (list :list-enter "List: Select / Play"
         (lambda () (cond ((%pl-active) (%playlist-jump (%sel) (pane-pl-cursor (%sel))))
                          ((%rc-active) (%recent-open (%sel) (pane-recent-cursor (%sel)))))) "Return")
   (list :list-delete "List: Delete selection"
         (lambda () (cond ((%pl-active) (%pl-delete-cursor (%sel)))
                          ((%rc-active) (%recent-remove (%sel) (pane-recent-cursor (%sel)))))) "Delete")
   ;; Shift+HJKL: reorder the row when a list is focused, otherwise swap the pane's position with its neighbor.
   (list :swap-up    "List: Move selection up / Swap pane up"
         (lambda () (cond ((%pl-active) (%pl-cursor-reorder (%sel) -1)) ((%sel) (%swap-dir (%sel) :up)))) "Shift+K")
   (list :swap-down  "List: Move selection down / Swap pane down"
         (lambda () (cond ((%pl-active) (%pl-cursor-reorder (%sel) 1)) ((%sel) (%swap-dir (%sel) :down)))) "Shift+J")
   (list :swap-left  "Swap pane left"
         (lambda () (when (and (%sel) (not (%pl-active)) (not (%rc-active))) (%swap-dir (%sel) :left))) "Shift+H")
   (list :swap-right "Swap pane right"
         (lambda () (when (and (%sel) (not (%pl-active)) (not (%rc-active))) (%swap-dir (%sel) :right))) "Shift+L")
   (list :next-pane  "Next pane"        #'cmd-other-pane "Tab")
   (list :prev-pane  "Previous pane"    #'cmd-prev-pane "Shift+Tab")
   (list :split-h    "Split left/right (prefix=pane count)" #'cmd-split-right "S")
   (list :split-v    "Split top/bottom (prefix=pane count)" #'cmd-split-down "Shift+S")
   (list :close-pane "Close pane"    #'cmd-close-pane "X")
   (list :open-file  "Open File"  #'%open-file-dialog "Control+O")
   (list :open-folder "Open Folder" #'%open-folder-dialog "Control+Shift+O")
   (list :quit       "Quit"        (lambda () (when *window* (dotnet:invoke *window* "Close"))) "Q")))

(defvar *keybinds* nil "alist of user overrides (id . \"key\"). Persisted to keymap.lisp.")
(defvar *keymap* (make-hash-table :test 'equal) "key string -> command id.")

(defun %cmd-key (c) (or (cdr (assoc (first c) *keybinds*)) (fourth c)))
(defun %rebuild-keymap ()
  (clrhash *keymap*)
  (dolist (c *commands*)
    (let ((k (%cmd-key c))) (when (and k (plusp (length k))) (setf (gethash k *keymap*) (first c))))))
(defun %run-command (id) (let ((c (find id *commands* :key #'first))) (when c (funcall (third c)))))
(%rebuild-keymap)

(defun %take-count ()
  "Take the numeric prefix (*pending*) as an integer and clear it. nil if none."
  (prog1 (and (plusp (length *pending*)) (parse-integer *pending* :junk-allowed t))
    (setf *pending* "") (%show-pending)))

(defun %key-string (key mods)
  "Normalize a Key name + modifiers into \"Control+Shift+X\" form (fixed order)."
  (let ((parts nil))
    (when (search "Control" mods) (push "Control" parts))
    (when (search "Shift" mods) (push "Shift" parts))
    (when (search "Alt" mods) (push "Alt" parts))
    (format nil "~{~a+~}~a" (nreverse parts) key)))

(defun %save-keybinds ()
  (%write-state "keymap.lisp" *keybinds*))
(defun %load-keybinds ()
  (let ((d (%read-state "keymap.lisp")))
    (when (listp d) (setf *keybinds* d)))
  (%rebuild-keymap))

(defun %dispatch-key (key mods)
  "Core key dispatch, independent of the input source. KEY is an Avalonia-style key name
   (\"B\", \"Space\", \"D3\", \"Return\" …) and MODS a string that may contain Control/Shift/Alt.
   Returns T if the key was consumed by a command / digit accumulation.
   Fed both by the Avalonia KeyDown handler (Win/Mac) and by the native XI2 key hook (Linux:
   the video surface swallows Avalonia keyboard input, so keys arrive via NativeVideoInputLinux)."
  (%ui-activity)   ; key input also counts as activity, so restore the controls
  (handler-case
      (let ((digit (%key-digit key)))
        (cond
          ;; A bare modifier press arrives before the key it modifies (3 then Shift then S);
          ;; treating it as an unassigned key would throw away the count.
          ((member key '("LeftShift" "RightShift" "LeftCtrl" "RightCtrl" "LeftAlt" "RightAlt"
                         "LWin" "RWin" "ShiftLeft" "ShiftRight" "ControlLeft" "ControlRight"
                         "AltLeft" "AltRight" "MetaLeft" "MetaRight")
                   :test #'string=)
           (return-from %dispatch-key nil))
          (digit
           (setf *pending* (concatenate 'string *pending* (string digit)))
           (%show-pending) (return-from %dispatch-key t))
          ;; Backspace edits the numeric prefix being typed (e.g. 100 -> 10). Only while a prefix is
          ;; pending; otherwise fall through so Backspace can act as a normal (unbound) key.
          ((and (string= key "Back") (plusp (length *pending*)))
           (setf *pending* (subseq *pending* 0 (1- (length *pending*))))
           (%show-pending) (return-from %dispatch-key t))
          ((string= key "G")
           (when (and (%sel) (plusp (length *pending*)))
             (%pane-goto (%sel) (parse-integer *pending*)))
           (setf *pending* "") (%show-pending) (return-from %dispatch-key t)))
        ;; Run command (count-aware commands consume it internally via %take-count).
        (let ((id (gethash (%key-string key mods) *keymap*)))
          (cond
            (id (%run-command id)
                ;; Cleanup for commands that did not consume the count (split, etc.).
                (when (plusp (length *pending*)) (setf *pending* "") (%show-pending))
                t)
            (t ;; Unassigned key: discard any leftover count (mistyped digits, etc.).
               (setf *pending* "") (%show-pending) nil))))
    (error (er) (log-err "dispatch-key" er) nil)))

(defun %phys->key (phys)
  "Map an Avalonia PhysicalKey enum name to the Key-style name the keymap uses. Only the few names
   that differ need fixing: DigitN -> DN, Enter -> Return. Letters (A..Z), Space, NumPadN already match."
  (cond ((null phys) nil)
        ((and (= (length phys) 6) (string= (subseq phys 0 5) "Digit")) (format nil "D~a" (char phys 5)))
        ((string= phys "Enter") "Return")
        (t phys)))

(defun %on-key (e)
  "Avalonia KeyDown handler (Windows and macOS). On Linux/X11 the libvlc video surface eats
   Avalonia keyboard input, so there the native XI2 hook (%native-key) is the sole dispatcher and
   this returns early. On macOS the libvlc NSView does NOT swallow keys — Avalonia KeyDown fires
   normally — so we dispatch here and need no CGEventTap for the keyboard (avoids the Accessibility
   permission requirement)."
  (when (%linux-x11-p) (return-from %on-key))
  (handler-case
      (let* ((key0 (dotnet:invoke (dotnet:invoke e "get_Key") "ToString"))
             (mods (dotnet:invoke (dotnet:invoke e "get_KeyModifiers") "ToString"))
             ;; A Japanese IME (etc.) swallows bare letter/space/digit shortcuts and reports them as
             ;; Key.ImeProcessed, so the keymap lookup finds nothing. PhysicalKey still carries the
             ;; real key regardless of IME state — fall back to it (normalized) so shortcuts keep working.
             (key (if (string= key0 "ImeProcessed")
                      (%phys->key (ignore-errors (dotnet:invoke (dotnet:invoke e "get_PhysicalKey") "ToString")))
                      key0)))
        (when (and key (%dispatch-key key mods))
          (dotnet:invoke e "set_Handled" t)))
    (error (er) (log-err "on-key" er))))

(defun %native-key (keystr)
  "Native key hook callback (Linux XI2 / macOS CGEventTap). KEYSTR is a normalized name already
   in \"Control+Shift+B\" form. Runs on the native hook thread, so post to the UI thread."
  (%ui-post
   (lambda ()
     (handler-case
         ;; Split trailing key from modifier prefix (\"Control+Shift+B\" -> mods=\"Control Shift\", key=\"B\").
         (let* ((pos (position #\+ keystr :from-end t))
                (key (if pos (subseq keystr (1+ pos)) keystr))
                (mods (if pos (subseq keystr 0 pos) "")))
           (%dispatch-key key mods))
       (error (er) (log-err "native-key" er))))))
