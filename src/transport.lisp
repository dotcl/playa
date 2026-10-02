;;;; transport.lisp — Timer that periodically updates the transport of all panes.
;;;;
;;;; Each pane has its own bar (%pane-tick in pane.lisp), so here we just loop over
;;;; all panes every 500ms and refresh. Hidden (unfocused) panes are updated too, to retain volume.
(in-package :playa)

(defvar *transport-timer* nil)

(defun %start-transport-timer ()
  (let ((timer (dotnet:new "Avalonia.Threading.DispatcherTimer")))
    (dotnet:invoke timer "set_Interval" (dotnet:static "System.TimeSpan" "FromMilliseconds" 500d0))
    (dotnet:add-event timer "Tick"
                      (lambda (s e) (declare (ignore s e))
                        (dolist (pn *panes*) (ignore-errors (%pane-tick pn)))
                        (%push-pane-rects)))   ; keep drag&drop rects fresh against window move/resize
    (dotnet:invoke timer "Start")
    (setf *transport-timer* timer))
  ;; Compressor meters move faster than the 500 ms transport tick can show: their own 100 ms timer,
  ;; which only does work for panes whose compressor is on.
  (let ((meter (dotnet:new "Avalonia.Threading.DispatcherTimer")))
    (dotnet:invoke meter "set_Interval" (dotnet:static "System.TimeSpan" "FromMilliseconds" 100d0))
    (dotnet:add-event meter "Tick"
                      (lambda (s e) (declare (ignore s e))
                        (dolist (pn *panes*)
                          (when (or (pane-compress pn) (pane-denoise pn))
                            (ignore-errors (%update-compressor-meter pn))))))
    (dotnet:invoke meter "Start")))

;;; --- Automatically hide the controls when idle ------------------------------------
;;; Policy (user's wish): hide the transport strip / selection frame / cursor, but keep the menu.
;;; Hide "only the playing panes" (stopped panes are not in the way even if shown).
;;; Restore on pointer movement (non-video=Avalonia / over video=WH_MOUSE_LL hook) and key input.
(defun %set-cursor-hidden (hide)
  "Hide/restore the window's cursor (over the native video child window a separate hook is not yet supported = may still show)."
  (ignore-errors
    (when *window*
      (dotnet:invoke *window* "set_Cursor"
                     (if hide (dotnet:new "Avalonia.Input.Cursor"
                                          (dotnet:static "Avalonia.Input.StandardCursorType" "None"))
                         nil)))))

(defun %ui-hide ()
  "Hide the transport strip and selection frame of playing panes, and hide the cursor too. Don't touch stopped panes."
  (unless *ui-hidden*
    (setf *ui-hidden* t)
    (dolist (pn *panes*)
      (when (ignore-errors (dotnet:invoke (pane-media-player pn) "get_IsPlaying"))
        (ignore-errors (dotnet:invoke (pane-strip pn) "set_IsVisible" nil))
        (ignore-errors (dotnet:invoke (pane-container pn) "set_BorderBrush" (brush "Transparent")))))
    (%set-cursor-hidden t))
  (ignore-errors (when *idle-timer* (dotnet:invoke *idle-timer* "Stop"))))

(defun %ui-show ()
  "Return to normal display (restore the strip/frame per focus via %apply-selection)."
  (when *ui-hidden*
    (setf *ui-hidden* nil)
    (%apply-selection)
    (%set-cursor-hidden nil)))

(defun %idle-reset ()
  "Rewind the idle timer (Stop->Start)."
  (ignore-errors
    (when *idle-timer*
      (dotnet:invoke *idle-timer* "Stop")
      (dotnet:invoke *idle-timer* "Start"))))

(defun %ui-activity ()
  "Call on pointer movement / key input. If hidden, return to display, and rewind the idle timer."
  (when *ui-hidden* (%ui-show))
  (%idle-reset))

(defun %start-idle-timer ()
  (let ((timer (dotnet:new "Avalonia.Threading.DispatcherTimer")))
    (dotnet:invoke timer "set_Interval"
                   (dotnet:static "System.TimeSpan" "FromMilliseconds" (coerce *idle-ms* 'double-float)))
    (dotnet:add-event timer "Tick" (lambda (s e) (declare (ignore s e)) (%ui-hide)))
    (setf *idle-timer* timer)
    (dotnet:invoke timer "Start")))

(defun %register-activity ()
  "Receive mouse movement over the video (native child window) as activity."
  (let ((h (dotnet:make-delegate "System.Action" (lambda () (%ui-post #'%ui-activity)))))
    (when (%windows-p)
      (ignore-errors (dotnet:static "Playa.NativeVideoInput" "SetActivityHandler" h)))
    (when (%linux-x11-p)
      (ignore-errors (dotnet:static "Playa.NativeVideoInputLinux" "SetActivityHandler" h))
      (%setup-linux-keys))
    ;; macOS needs nothing here: Avalonia raises KeyDown and PointerMoved even over the libvlc
    ;; NSView, so %on-key and the window PointerMoved handler already cover keys and idle-hide
    ;; activity — no CGEventTap (and thus no Accessibility permission) is required.
    ))

(defun %setup-linux-keys ()
  "On Linux/X11 the libvlc video surface prevents Avalonia from raising KeyDown, so keyboard
   input is captured from XI2 raw key events and dispatched via %native-key. Start the input
   thread up front so it also works on audio-only / empty panes (no video → no Ensure())."
  (ignore-errors
    (dotnet:static "Playa.NativeVideoInputLinux" "SetKeyHandler"
                   (dotnet:make-delegate
                    "System.Action`1[[System.String, System.Private.CoreLib]]"
                    #'%native-key))
    (dotnet:static "Playa.NativeVideoInputLinux" "StartInput")))

(defun %setup-win-thumbnail (win)
  "On Windows: make the Alt+Tab / taskbar thumbnail and Aero-Peek preview show a *blurred* still of
   the window instead of the live surface. Must be called after the window is shown so
   TryGetPlatformHandle returns the real HWND. See WindowThumbnail.cs for the DWM mechanism."
  (ignore-errors
    (let* ((ph   (dotnet:invoke win "TryGetPlatformHandle"))
           (hwnd (and ph (dotnet:invoke ph "get_Handle"))))
      (when hwnd
        (dotnet:static "Playa.WindowThumbnail" "Enable" hwnd)))))

(defun %setup-linux-xdnd (win)
  "On Linux/X11: register the Avalonia window as an XDND drop target via the proxy mechanism.
   Must be called after the Window is shown so TryGetPlatformHandle returns the real XID."
  (ignore-errors
    (let* ((ph   (dotnet:invoke win "TryGetPlatformHandle"))
           (xid  (and ph (dotnet:invoke ph "get_Handle"))))
      (when xid
        (dotnet:static "Playa.NativeVideoInputLinux" "SetAvaloniaWindow" xid)
        (dotnet:static "Playa.NativeVideoInputLinux" "SetFileDropHandler"
          (dotnet:make-delegate
           "System.Action`2[[System.String, System.Private.CoreLib],[System.Int32, System.Private.CoreLib]]"
           (lambda (paths-str pane-idx)
             (%ui-post
               (lambda ()
                 (let* ((paths (%split-lines paths-str))
                        (pane  (or (and (>= pane-idx 0) (nth pane-idx *panes*))
                                   *selected-pane*)))
                   (when (and pane paths)
                     (pane-feed-files pane paths))))))))))))

