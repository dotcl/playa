;;;; menu.lisp — the NativeMenu menu bar and the macOS application menu.
;;;;
;;;; Split out of app.lisp. One menu definition is attached to the window and shown
;;;; via a NativeMenuBar control: on macOS Avalonia exports it to the system menu bar,
;;;; on Windows and Linux the control draws it inside the window. Same definition
;;;; everywhere -- no per-OS menu code and no double menu.
(in-package :playa)

;;; One menu definition (NativeMenu) is attached to the window and shown via a NativeMenuBar
;;; control (see build-main-window). On macOS Avalonia exports it to the system menu bar at the
;;; top of the screen; on Win/Linux the NativeMenuBar draws it inside the window. Same definition
;;; everywhere — no per-OS menu code, and no double menu.
(defun %native-menu-item (header fn)
  (let ((mi (dotnet:new "Avalonia.Controls.NativeMenuItem" header)))
    (when fn (dotnet:add-event mi "Click" (lambda (s e) (declare (ignore s e))
                                            (handler-case (funcall fn) (error (er) (log-err "nmenu" er))))))
    mi))

(defun %native-submenu (header)
  "A NativeMenuItem carrying an (empty) NativeMenu, returned as (values item submenu)."
  (let ((item (dotnet:new "Avalonia.Controls.NativeMenuItem" header))
        (sub  (dotnet:new "Avalonia.Controls.NativeMenu")))
    (dotnet:invoke item "set_Menu" sub)
    (values item sub)))

(defun %refresh-native-recent-menu ()
  "Repopulate the Recent Files submenu (NativeMenu) from *recent*."
  (when *native-recent-menu*
    (ignore-errors
      (let ((items (dotnet:invoke *native-recent-menu* "get_Items")))
        (dotnet:invoke items "Clear")
        (if *recent*
            (dolist (p *recent*)
              (let ((pp p))
                (dotnet:invoke items "Add"
                               (%native-menu-item (%basename pp)
                                 (lambda () (when *selected-pane*
                                              (pane-feed-files *selected-pane* (list pp))))))))
            (dotnet:invoke items "Add" (%native-menu-item "(none)" nil)))))))

(defun %build-native-menu ()
  "Build the File / Settings / Help menu bar as a NativeMenu (shown via NativeMenuBar on all OSes)."
  (let ((menu (dotnet:new "Avalonia.Controls.NativeMenu")))
    (flet ((add-top (item) (dotnet:invoke (dotnet:invoke menu "get_Items") "Add" item)))
      ;; File
      (multiple-value-bind (file fsub) (%native-submenu "File")
        (let ((fi (dotnet:invoke fsub "get_Items")))
          (dotnet:invoke fi "Add" (%native-menu-item "Open File…"   #'%open-file-dialog))
          (dotnet:invoke fi "Add" (%native-menu-item "Open Folder…" #'%open-folder-dialog))
          (multiple-value-bind (recent rsub) (%native-submenu "Recent Files")
            (setf *native-recent-menu* rsub)
            (dotnet:invoke fi "Add" recent))
          (%refresh-native-recent-menu))
        (add-top file))
      ;; Settings
      (multiple-value-bind (settings ssub) (%native-submenu "Settings")
        (dotnet:invoke (dotnet:invoke ssub "get_Items") "Add" (%native-menu-item "Settings…" #'%open-settings))
        (add-top settings))
      ;; Help — on macOS "About playa" lives in the application (playa) menu (see %setup-mac-app-menu),
      ;; so Help there is just Key list; on Win/Linux there is no app menu, so include About here too.
      (multiple-value-bind (help hsub) (%native-submenu "Help")
        (let ((hi (dotnet:invoke hsub "get_Items")))
          (dotnet:invoke hi "Add" (%native-menu-item "Key list" #'%show-keylist))
          (unless (%macos-p)
            (dotnet:invoke hi "Add" (dotnet:new "Avalonia.Controls.NativeMenuItemSeparator"))
            (dotnet:invoke hi "Add" (%native-menu-item "About playa" #'%about))))
        (add-top help)))
    menu))

(defun %setup-mac-app-menu (app)
  "macOS: put an \"About playa\" item in the application (leftmost, bold) menu — the one Avalonia
   otherwise fills with a generic \"About Avalonia\". A bare NativeMenuItem (no child menu) added to
   the APP-level NativeMenu lands in that menu; Avalonia auto-appends Services/Hide/Quit after it.
   Must run in the App ctor (before framework init). This is separate from the WINDOW-level
   NativeMenu (File/Settings/Help) attached in build-main-window."
  (handler-case
      (let ((about (dotnet:new "Avalonia.Controls.NativeMenuItem" "About playa"))
            (menu  (dotnet:new "Avalonia.Controls.NativeMenu")))
        (dotnet:add-event about "Click"
                          (lambda (s e) (declare (ignore s e))
                            (handler-case (%about) (error (er) (log-err "about" er)))))
        (dotnet:invoke (dotnet:invoke menu "get_Items") "Add" about)
        (dotnet:static "Avalonia.Controls.NativeMenu" "SetMenu" app menu))
    (error (e) (log-err "mac-app-menu" e))))

(dotnet:define-class "Playa.App" ("Avalonia.Application")
  (:ctor ()
    (handler-case
        (let ((styles (dotnet:invoke self "get_Styles"))
              (theme  (dotnet:new "Avalonia.Themes.Fluent.FluentTheme")))
          ;; Application.Name drives the macOS application (leftmost, bold) menu title.
          ;; Without it Avalonia labels it "Avalonia Application" even when CFBundleName is set.
          (ignore-errors (dotnet:invoke self "set_Name" "playa"))
          ;; macOS: give the app menu an "About playa" (replacing Avalonia's default "About Avalonia").
          (when (%macos-p) (%setup-mac-app-menu self))
          (dotnet:invoke styles "Add" theme))
      (error (e) (log-err "ctor" e))))
  (:methods
    ("OnFrameworkInitializationCompleted" () :returns Void :override t
      (handler-case
          (let ((life (dotnet:invoke self "get_ApplicationLifetime"))
                (win  (build-main-window)))
            (dotnet:invoke life "set_MainWindow" win)
            (%register-single-instance)
            ;; macOS: Finder "Open With" / Dock / file-association launches arrive as Apple Events.
            (when (%macos-p) (%enable-file-open self)))
        (error (e) (log-err "init" e))))))
