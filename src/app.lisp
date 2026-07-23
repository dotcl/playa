;;;; app.lisp — Avalonia.Application emit + main window + startup entry point.
(in-package :playa)

(defvar *target-path* nil "File passed as a startup argument (if any, played in the first pane).")

;;; --- Main window --------------------------------------------------
(defun build-main-window ()
  (%ensure-libvlc)
  (let* ((win  (dotnet:new "Avalonia.Controls.Window"))
         (host (dotnet:new "Avalonia.Controls.Border"))
         ;; A single pane if a startup argument is given; otherwise restore the session; otherwise an empty pane.
         (root (or (and (null *target-path*) (%restore-tree)) (make-player-pane))))
    (setf *host* host *root* root *panes* (%leaves root) *selected-pane* (first (%leaves root)) *window* win)
    (dotnet:invoke win "set_Title" "playa")
    ;; Window/taskbar icon (playa.ico copied to the output).
    (ignore-errors
      (let ((ico (concatenate 'string (dotnet:static "System.AppContext" "BaseDirectory") "playa.ico")))
        (when (%file-exists ico)
          (dotnet:invoke win "set_Icon" (dotnet:new "Avalonia.Controls.WindowIcon" ico)))))
    (dotnet:invoke win "set_Width" 1000d0)
    (dotnet:invoke win "set_Height" 640d0)
    ;; In debug mode, keep on top + fixed position (for screenshot verification).
    (when *debug*
      (ignore-errors
        (dotnet:invoke win "set_Topmost" t)
        (dotnet:invoke win "set_WindowStartupLocation"
                       (dotnet:static "Avalonia.Controls.WindowStartupLocation" "Manual"))
        (dotnet:invoke win "set_Position" (dotnet:new "Avalonia.PixelPoint" 80 80))))
    (%rebuild)
    (%apply-selection)
    ;; Top menu bar + split-tree host. A transparent overlay Canvas on top (for the drag ghost).
    (let ((dock (dotnet:new "Avalonia.Controls.DockPanel"))
          ;; One menu definition (NativeMenu) shown via a NativeMenuBar control: on macOS Avalonia
          ;; moves it to the system menu bar (top of screen) and the in-window bar renders nothing;
          ;; on Win/Linux the NativeMenuBar draws it inside the window. No per-OS branching, and no
          ;; double menu (the old Avalonia.Controls.Menu + NativeMenu.SetMenu combo showed both).
          (menu (dotnet:new "Avalonia.Controls.NativeMenuBar"))
          (plp  (%build-playlist-panel))
          (rcp  (%build-recent-panel))
          (grid (dotnet:new "Avalonia.Controls.Grid"))
          (overlay (dotnet:new "Avalonia.Controls.Canvas")))
      (setf *menu-bar* menu)
      (dotnet:static "Avalonia.Controls.NativeMenu" "SetMenu" win (%build-native-menu))
      (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" menu (dotnet:static "Avalonia.Controls.Dock" "Top"))
      ;; Single shared side panels, docked at the window's left (below the menu), spanning all panes.
      (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" plp (dotnet:static "Avalonia.Controls.Dock" "Left"))
      (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" rcp (dotnet:static "Avalonia.Controls.Dock" "Left"))
      (let ((dc (dotnet:invoke dock "get_Children")))
        (dotnet:invoke dc "Add" menu)
        (dotnet:invoke dc "Add" plp)       ; left (hidden by default)
        (dotnet:invoke dc "Add" rcp)       ; left (hidden by default)
        (dotnet:invoke dc "Add" host))
      ;; The overlay does not steal input (IsHitTestVisible=nil). Added to the Grid last to bring it to front.
      (dotnet:invoke overlay "set_IsHitTestVisible" nil)
      (setf *overlay* overlay)
      (let ((gc (dotnet:invoke grid "get_Children")))
        (dotnet:invoke gc "Add" dock)
        (dotnet:invoke gc "Add" overlay))
      (dotnet:invoke win "set_Content" grid))
    ;; vi-style keys: Tunnel + handledEventsToo so the window receives them first (not eaten by Slider, etc.).
    (%add-pointer-handler win "KeyDownEvent" "Avalonia.Input.KeyEventArgs"
                          (lambda (s e) (declare (ignore s)) (%on-key e)))
    ;; Hide controls when idle: restore on pointer movement (non-video). NativeVideoInput covers movement over video.
    (%add-pointer-handler win "PointerMovedEvent" "Avalonia.Input.PointerEventArgs"
                          (lambda (s e) (declare (ignore s e)) (%ui-activity)))
    (%register-activity)
    (%setup-pane-drag)                  ; enable drag&drop pane swapping (Windows)
    ;; Save the session on exit.
    (dotnet:add-event win "Closed" (lambda (s e) (declare (ignore s e)) (ignore-errors (%save-session))))
    (%start-transport-timer)           ; periodically update each pane's dedicated bar
    (%start-idle-timer)                ; automatically hide controls when idle
    ;; Once the window is shown the X11 platform handle is valid — set up XDND (Linux only).
    (dotnet:add-event win "Opened"
                      (lambda (s e) (declare (ignore s e))
                        (when (%linux-x11-p) (%setup-linux-xdnd win))
                        (when (%windows-p) (%setup-win-thumbnail win))   ; blurred Alt+Tab / taskbar preview
                        (%flush-pending-open)))   ; cold-start macOS file activation
    ;; If a startup-argument file exists, play it in the first pane.
    (when (and *target-path* (%file-exists *target-path*))
      (dotnet:add-event win "Opened"
                        (lambda (s e) (declare (ignore s e))
                          (pane-open-files root (list *target-path*)))))
    (%maybe-autoclose win)
    win))

;;; --- For verification: auto-close after a set time via PLAYA_AUTOCLOSE_MS (and *debug*) ----
(defun %maybe-autoclose (win)
  (when *debug*
    (let ((s (dotnet:static "System.Environment" "GetEnvironmentVariable" "PLAYA_AUTOCLOSE_MS")))
      (when (and s (plusp (length s)))
        (let ((ms (parse-integer s :junk-allowed t))
              (timer (dotnet:new "Avalonia.Threading.DispatcherTimer")))
          (when (and ms (plusp ms))
            (dotnet:invoke timer "set_Interval"
                           (dotnet:static "System.TimeSpan" "FromMilliseconds" (coerce ms 'double-float)))
            (dotnet:add-event timer "Tick"
                              (lambda (sndr e) (declare (ignore sndr e))
                                (dotnet:invoke timer "Stop")
                                (ignore-errors (dotnet:invoke win "Close"))))
            (dotnet:invoke timer "Start")))))))

;;; --- Emit the Avalonia.Application subclass from Lisp -------------------
(defun %open-in-active-pane (paths)
  "Play PATHS in the active pane (fallback: first pane) and bring the window to front.
   Posts to the UI thread, so it is safe to call from any thread."
  (%ui-post
   (lambda ()
     (handler-case
         (let ((paths (remove-if-not #'%file-exists paths)))
           (when paths
             (let ((pane (or (%sel) (first *panes*))))
               (if pane
                   (progn
                     (pane-feed-files pane paths)
                     (when *window*
                       (ignore-errors
                         (dotnet:invoke *window* "set_WindowState"
                                        (dotnet:static "Avalonia.Controls.WindowState" "Normal")))
                       (ignore-errors (dotnet:invoke *window* "Activate"))))
                   ;; Cold start: the file-activation event beat the window. Stash the paths;
                   ;; %flush-pending-open opens them once the window is up.
                   (setf *pending-open* (append *pending-open* paths))))))
       (error (e) (log-err "open-active" e))))))

(defun %flush-pending-open ()
  "Open any files stashed by %open-in-active-pane before panes existed (cold-start activation)."
  (when *pending-open*
    (let ((paths *pending-open*))
      (setf *pending-open* nil)
      (%open-in-active-pane paths))))

(defun %open-external (data)
  "Paths (newline-joined) sent over the Pipe from another process (2nd and later Windows launches).
   Opened in the active pane. Called from the Pipe server thread."
  (%open-in-active-pane (%split-lines data)))

;;; --- macOS file activation (Finder "Open With" / Dock drop / file association) ----------
;;; These arrive as Apple Events (not argv), surfaced by Avalonia as
;;; IActivatableLifetime.Activated with ActivationKind.File. We route them to the active pane.
(defparameter *activation-kind-file* 10
  "ActivationKind.File enum value (Avalonia.Controls.ApplicationLifetimes.ActivationKind).")

(defun %activated-file-paths (e)
  "Local paths from an ActivatedEventArgs e, only when Kind=File. Empty list otherwise."
  (handler-case
      (let ((kind (dotnet:static "System.Convert" "ToInt32" (dotnet:invoke e "get_Kind"))))
        ;; enum compares awkwardly across the FFI; match by underlying int value.
        (if (= kind *activation-kind-file*)
            (let ((files (dotnet:invoke e "get_Files")) (paths '()))
              (when files
                (let ((en (dotnet:invoke files "GetEnumerator")))
                  (loop while (dotnet:invoke en "MoveNext")
                        do (let* ((item (dotnet:invoke en "get_Current"))
                                  (p (and item (dotnet:static
                                                "Avalonia.Platform.Storage.StorageProviderExtensions"
                                                "TryGetLocalPath" item))))
                             (when (and p (> (length p) 0)) (push p paths))))))
              (nreverse paths))
            '()))
    (error (err) (log-err "activated-file-paths" err) nil)))

(defun %enable-file-open (app)
  "macOS: subscribe to file-activation events (Finder Open With / Dock / file association) and
   open the files in the active pane. No-op on platforms without IActivatableLifetime."
  (handler-case
      (let* ((iface (dotnet:static "System.Type" "GetType"
                                   "Avalonia.Controls.ApplicationLifetimes.IActivatableLifetime, Avalonia.Controls"))
             (life  (and iface (dotnet:invoke app "TryGetFeature" iface))))
        (when life
          (dotnet:invoke life "add_Activated"
                         (dotnet:make-delegate
                          "System.EventHandler`1[[Avalonia.Controls.ApplicationLifetimes.ActivatedEventArgs, Avalonia.Controls]]"
                          (lambda (s e) (declare (ignore s))
                            (let ((paths (%activated-file-paths e)))
                              (when paths (%open-in-active-pane paths))))))))
    (error (e) (log-err "enable-file-open" e))))

(defun %register-single-instance ()
  "Register a path-receiving handler with SingleInstance (C#) (Windows only)."
  (when (%windows-p)
    (handler-case
        (dotnet:static "Playa.SingleInstance" "SetHandler"
                       (dotnet:make-delegate
                        "System.Action`1[[System.String, System.Private.CoreLib]]"
                        #'%open-external))
      (error (e) (log-err "register-si" e)))))

(defun run-playa (&optional target)
  "Host entry point. Start the AppBuilder and block until the window closes."
  (setf *debug* (let ((e (dotnet:static "System.Environment" "GetEnvironmentVariable" "PLAYA_DEBUG")))
                  (and e (plusp (length e)) t))
        *target-path* target)
  (%load-keybinds)   ; load the user's key settings (defaults if none)
  (%load-prefs)      ; general settings (open-mode, etc.)
  (%load-recent)     ; Recent Files
  (let* ((b    (dotnet:static-generic "Avalonia.AppBuilder" "Configure" (list "Playa.App")))
         (b    (dotnet:static "Avalonia.AppBuilderDesktopExtensions" "UsePlatformDetect" b))
         (args (dotnet:static-generic "System.Array" "Empty" (list "System.String"))))
    (dotnet:static "Avalonia.ClassicDesktopStyleApplicationLifetimeExtensions"
                   "StartWithClassicDesktopLifetime"
                   b args
                   (dotnet:static "Avalonia.Controls.ShutdownMode" "OnLastWindowClose"))))
