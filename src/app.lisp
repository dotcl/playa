;;;; app.lisp — Avalonia.Application emit + main window + startup entry point.
(in-package :playa)

(defvar *target-path* nil "File passed as a startup argument (if any, played in the first pane).")

;;; --- Open file/folder + menu bar ----------------------------
;;; Call Avalonia's StorageProvider directly from Lisp (no C# shim).
;;; OpenFilePickerAsync returns Task<IReadOnlyList<IStorageFile>>, so
;;; we attach a three-level nested Action<Task<...>> continuation to its completion (composable with make-delegate = verified).
(defparameter *cont-file-type*
  "System.Action`1[[System.Threading.Tasks.Task`1[[System.Collections.Generic.IReadOnlyList`1[[Avalonia.Platform.Storage.IStorageFile, Avalonia.Base]], System.Private.CoreLib]], System.Private.CoreLib]]")
(defparameter *cont-folder-type*
  "System.Action`1[[System.Threading.Tasks.Task`1[[System.Collections.Generic.IReadOnlyList`1[[Avalonia.Platform.Storage.IStorageFolder, Avalonia.Base]], System.Private.CoreLib]], System.Private.CoreLib]]")

(defun %storage-provider ()
  "The IStorageProvider of the main window (= TopLevel)."
  (and *window* (dotnet:invoke *window* "get_StorageProvider")))

(defun %storage-local-path (item)
  "Local path of an IStorageItem (nil if none). TryGetLocalPath is an extension method = static call."
  (ignore-errors
    (dotnet:static "Avalonia.Platform.Storage.StorageProviderExtensions" "TryGetLocalPath" item)))

(defun %on-picker-task (task cont-type fn)
  "After Task<IReadOnlyList<...>> completes, collect the result elements into a Lisp list and call fn.
   The continuation runs on the thread pool, so any UI-touching work must be %ui-post'd inside fn."
  (let ((cont (dotnet:make-delegate cont-type
                (lambda (tk)
                  (handler-case
                      (let* ((res (dotnet:invoke tk "get_Result"))
                             (n   (if res (dotnet:invoke res "get_Count") 0))
                             (items nil))
                        (dotimes (i n) (push (dotnet:invoke res "get_Item" i) items))
                        (funcall fn (nreverse items)))
                    (error (e) (log-err "picker-task" e)))))))
    (dotnet:invoke task "ContinueWith" cont)))

(defun %open-file-dialog ()
  (ignore-errors
    (let ((sp (%storage-provider)))
      (when sp
        (let ((opts (dotnet:new "Avalonia.Platform.Storage.FilePickerOpenOptions")))
          (dotnet:invoke opts "set_Title" "Open File")
          (dotnet:invoke opts "set_AllowMultiple" t)
          (%on-picker-task (dotnet:invoke sp "OpenFilePickerAsync" opts) *cont-file-type*
            (lambda (items)
              (let ((paths (remove nil (mapcar #'%storage-local-path items))))
                (when paths
                  (%ui-post (lambda () (when *selected-pane*
                                         (pane-feed-files *selected-pane* paths)))))))))))))

(defun %open-folder-dialog ()
  (ignore-errors
    (let ((sp (%storage-provider)))
      (when sp
        (let ((opts (dotnet:new "Avalonia.Platform.Storage.FolderPickerOpenOptions")))
          (dotnet:invoke opts "set_Title" "Open Folder")
          (dotnet:invoke opts "set_AllowMultiple" nil)
          (%on-picker-task (dotnet:invoke sp "OpenFolderPickerAsync" opts) *cont-folder-type*
            (lambda (items)
              (let ((dir (and items (%storage-local-path (first items)))))
                (when dir
                  (%ui-post (lambda ()
                              (let ((fs (%dir-media-files dir)))
                                (when (and *selected-pane* fs)
                                  (pane-feed-files *selected-pane* fs))))))))))))))

(defun %capture-key (owner cb)
  "Capture the next key pressed and pass it to cb in \"Control+Shift+X\" form. Cancel with Esc."
  (let ((w  (dotnet:new "Avalonia.Controls.Window"))
        (tb (dotnet:new "Avalonia.Controls.TextBlock")))
    (dotnet:invoke tb "set_Text" "Press the key to assign (Esc to cancel)")
    (dotnet:invoke tb "set_Margin" (thickness 20))
    (dotnet:invoke w "set_Title" "Capture Key")
    (dotnet:invoke w "set_SizeToContent" (dotnet:static "Avalonia.Controls.SizeToContent" "WidthAndHeight"))
    (dotnet:invoke w "set_WindowStartupLocation" (dotnet:static "Avalonia.Controls.WindowStartupLocation" "CenterOwner"))
    (dotnet:invoke w "set_Content" tb)
    (%add-pointer-handler w "KeyDownEvent" "Avalonia.Input.KeyEventArgs"
      (lambda (s e) (declare (ignore s))
        (let* ((key0 (dotnet:invoke (dotnet:invoke e "get_Key") "ToString"))
               (mods (dotnet:invoke (dotnet:invoke e "get_KeyModifiers") "ToString"))
               ;; Same IME fallback as %on-key: a Japanese IME reports letter/digit keys as
               ;; Key.ImeProcessed, so resolve the real key via PhysicalKey when capturing a binding.
               (key (or (if (string= key0 "ImeProcessed")
                            (%phys->key (ignore-errors (dotnet:invoke (dotnet:invoke e "get_PhysicalKey") "ToString")))
                            key0)
                        key0)))
          (unless (member key '("LeftShift" "RightShift" "LeftCtrl" "RightCtrl"
                                "LeftAlt" "RightAlt" "LWin" "RWin") :test #'string=)
            (dotnet:invoke e "set_Handled" t)
            (dotnet:invoke w "Close")
            (unless (string= key "Escape") (funcall cb (%key-string key mods)))))))
    (dotnet:invoke w "ShowDialog" (or owner *window*))))

(defun %build-keys-panel (owner)
  "Key settings panel: command list + current keys, with a button to reassign. owner is the parent window for %capture-key."
  (let ((scroll (dotnet:new "Avalonia.Controls.ScrollViewer"))
        (root (dotnet:new "Avalonia.Controls.StackPanel"))
        (btns nil))
    (dotnet:invoke root "set_Margin" (thickness 8))
    (dolist (c *commands*)
      (let ((row (dotnet:new "Avalonia.Controls.DockPanel"))
            (lbl (dotnet:new "Avalonia.Controls.TextBlock"))
            (kb  (dotnet:new "Avalonia.Controls.Button"))
            (cc  c))
        (dotnet:invoke lbl "set_Text" (second cc))
        (dotnet:invoke lbl "set_Foreground" (brush "Gainsboro"))
        (dotnet:invoke lbl "set_VerticalAlignment" (valign "Center"))
        (dotnet:invoke lbl "set_TextWrapping" (dotnet:static "Avalonia.Media.TextWrapping" "Wrap"))
        (dotnet:invoke lbl "set_Margin" (dotnet:new "Avalonia.Thickness" 0d0 2d0 8d0 2d0))
        (dotnet:invoke kb "set_Content" (or (%cmd-key cc) "(none)"))
        (dotnet:invoke kb "set_Width" 140d0)
        (dotnet:invoke kb "set_VerticalAlignment" (valign "Center"))
        (dotnet:invoke kb "set_Margin" (dotnet:new "Avalonia.Thickness" 0d0 2d0 0d0 2d0))
        (dotnet:add-event kb "Click"
          (lambda (s e) (declare (ignore s e))
            (%capture-key owner (lambda (keystr)
                              (setf *keybinds* (cons (cons (first cc) keystr)
                                                     (remove (first cc) *keybinds* :key #'car)))
                              (%rebuild-keymap) (%save-keybinds)
                              (ignore-errors (dotnet:invoke kb "set_Content" keystr))))))
        (push (cons cc kb) btns)
        ;; Key button fixed on the right; the description fills the rest and wraps so it is fully readable.
        (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" kb (dotnet:static "Avalonia.Controls.Dock" "Right"))
        (let ((rc (dotnet:invoke row "get_Children"))) (dotnet:invoke rc "Add" kb) (dotnet:invoke rc "Add" lbl))
        (dotnet:invoke (dotnet:invoke root "get_Children") "Add" row)))
    (let ((reset (dotnet:new "Avalonia.Controls.Button")))
      (dotnet:invoke reset "set_Content" "Reset to defaults")
      (dotnet:invoke reset "set_Margin" (dotnet:new "Avalonia.Thickness" 0d0 8d0 0d0 0d0))
      (dotnet:add-event reset "Click"
        (lambda (s e) (declare (ignore s e))
          (setf *keybinds* nil) (%rebuild-keymap) (%save-keybinds)
          (dolist (cb btns) (ignore-errors (dotnet:invoke (cdr cb) "set_Content" (or (fourth (car cb)) "(none)"))))))
      (dotnet:invoke (dotnet:invoke root "get_Children") "Add" reset))
    (dotnet:invoke scroll "set_Content" root)
    scroll))

(defun %ext-checkbox (ext boxes)
  "Create a checkbox for extension EXT and push (ext . cb) onto BOXES. Initial check = current registration state."
  (let ((cb (dotnet:new "Avalonia.Controls.CheckBox")))
    (dotnet:invoke cb "set_Content" (format nil ".~a" ext))
    (dotnet:invoke cb "set_Width" 92d0)
    (dotnet:invoke cb "set_Foreground" (brush "Gainsboro"))
    (dotnet:invoke cb "set_IsChecked" (if (%assoc-registered-p ext) t nil))
    (vector-push-extend (cons ext cb) boxes)
    cb))

(defun %build-assoc-panel ()
  "File association panel (Windows). Check per extension, and apply to register/unregister."
  (let ((p (dotnet:new "Avalonia.Controls.StackPanel"))
        (boxes (make-array 0 :adjustable t :fill-pointer 0)))
    (dotnet:invoke p "set_Margin" (thickness 12))
    (dotnet:invoke p "set_Spacing" 8d0)
    (let ((c (dotnet:invoke p "get_Children")))
      (if (not (%windows-p))
          (dotnet:invoke c "Add" (%about-text "File association is supported on Windows only."))
          (flet ((group (label exts)
                   (dotnet:invoke c "Add" (%about-text label t 12))
                   (let ((wrap (dotnet:new "Avalonia.Controls.WrapPanel")))
                     (dolist (ext exts)
                       (dotnet:invoke (dotnet:invoke wrap "get_Children") "Add" (%ext-checkbox ext boxes)))
                     (dotnet:invoke c "Add" wrap)))
                 (set-all (v)
                   (loop for i below (fill-pointer boxes)
                         do (dotnet:invoke (cdr (aref boxes i)) "set_IsChecked" v))))
            (dotnet:invoke c "Add" (%about-text "Associate the checked extensions with playa (current user only, no admin needed)."))
            (dotnet:invoke c "Add" (%about-text "Initially shows the current registration state. Press \"Apply\" after making changes."))
            (group "Video" *video-exts*)
            (group "Audio" *audio-exts*)
            ;; Select all / Clear all
            (let ((row (dotnet:new "Avalonia.Controls.StackPanel")))
              (dotnet:invoke row "set_Orientation" (dotnet:static "Avalonia.Layout.Orientation" "Horizontal"))
              (dotnet:invoke row "set_Spacing" 8d0)
              (let ((all (dotnet:new "Avalonia.Controls.Button")) (none (dotnet:new "Avalonia.Controls.Button")))
                (dotnet:invoke all "set_Content" "Select all")
                (dotnet:add-event all "Click" (lambda (s e) (declare (ignore s e)) (set-all t)))
                (dotnet:invoke none "set_Content" "Clear all")
                (dotnet:add-event none "Click" (lambda (s e) (declare (ignore s e)) (set-all nil)))
                (dotnet:invoke (dotnet:invoke row "get_Children") "Add" all)
                (dotnet:invoke (dotnet:invoke row "get_Children") "Add" none))
              (dotnet:invoke c "Add" row))
            ;; Apply
            (let ((apply (dotnet:new "Avalonia.Controls.Button"))
                  (status (%about-text "")))
              (dotnet:invoke apply "set_Content" "Apply (→ open Default Apps settings)")
              (dotnet:add-event apply "Click"
                (lambda (s e) (declare (ignore s e))
                  (let ((on nil) (off nil))
                    (loop for i below (fill-pointer boxes)
                          for entry = (aref boxes i)
                          if (eq t (dotnet:invoke (cdr entry) "get_IsChecked"))
                            do (push (car entry) on) else do (push (car entry) off))
                    (%assoc-register on)
                    (%assoc-unregister off)
                    (dotnet:invoke status "set_Text"
                                   (format nil "Applied: ~d registered / ~d unregistered." (length on) (length off)))
                    (when on (%open-default-apps)))))
              (dotnet:invoke c "Add" apply)
              (dotnet:invoke c "Add" status))
            (dotnet:invoke c "Add" (%about-text "After registering, set playa as the default in the \"Default Apps\" settings that open.")))))
    p))

(defun %build-general-panel ()
  "General settings panel: behavior when opening a file (Play now / Add)."
  (let ((p (dotnet:new "Avalonia.Controls.StackPanel")))
    (dotnet:invoke p "set_Margin" (thickness 12))
    (dotnet:invoke p "set_Spacing" 8d0)
    (let ((c (dotnet:invoke p "get_Children")))
      (dotnet:invoke c "Add" (%about-text "Behavior when opening a file" t 12))
      (dotnet:invoke c "Add" (%about-text "Applies to all of: drop, Open File, Recent Files, and association launch."))
      (let ((rplay (dotnet:new "Avalonia.Controls.RadioButton"))
            (rapp  (dotnet:new "Avalonia.Controls.RadioButton")))
        (dotnet:invoke rplay "set_Content" "Play now (add to playlist and play that file immediately)")
        (dotnet:invoke rapp  "set_Content" "Add to playlist only (keep current playback)")
        (dotnet:invoke rplay "set_GroupName" "openmode")
        (dotnet:invoke rapp  "set_GroupName" "openmode")
        (dotnet:invoke rplay "set_Foreground" (brush "Gainsboro"))
        (dotnet:invoke rapp  "set_Foreground" (brush "Gainsboro"))
        (dotnet:invoke rplay "set_IsChecked" (eq *open-mode* :play))
        (dotnet:invoke rapp  "set_IsChecked" (eq *open-mode* :append))
        (dotnet:add-event rplay "IsCheckedChanged"
          (lambda (s e) (declare (ignore s e))
            (when (eq t (dotnet:invoke rplay "get_IsChecked")) (setf *open-mode* :play) (%save-prefs))))
        (dotnet:add-event rapp "IsCheckedChanged"
          (lambda (s e) (declare (ignore s e))
            (when (eq t (dotnet:invoke rapp "get_IsChecked")) (setf *open-mode* :append) (%save-prefs))))
        (dotnet:invoke c "Add" rplay)
        (dotnet:invoke c "Add" rapp)))
    p))

(defun %open-settings ()
  "Settings window: groups \"General\", \"Keys\", and \"File association\" in tabs (paalam style)."
  (let* ((win (dotnet:new "Avalonia.Controls.Window"))
         (dock (dotnet:new "Avalonia.Controls.DockPanel"))
         (tabs (dotnet:new "Avalonia.Controls.TabControl"))
         (close (dotnet:new "Avalonia.Controls.Button")))
    (flet ((tab (header content)
             (let ((ti (dotnet:new "Avalonia.Controls.TabItem")))
               (dotnet:invoke ti "set_Header" header)
               (dotnet:invoke ti "set_Content" content)
               (dotnet:invoke (dotnet:invoke tabs "get_Items") "Add" ti))))
      (tab "General" (%build-general-panel))
      (tab "Keys" (%build-keys-panel win))
      (tab "File association" (%build-assoc-panel)))
    (dotnet:invoke close "set_Content" "Close")
    (dotnet:invoke close "set_HorizontalAlignment" (halign "Right"))
    (dotnet:invoke close "set_Margin" (thickness 8))
    (dotnet:add-event close "Click" (lambda (s e) (declare (ignore s e)) (dotnet:invoke win "Close")))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" close (dotnet:static "Avalonia.Controls.Dock" "Bottom"))
    (let ((dc (dotnet:invoke dock "get_Children")))
      (dotnet:invoke dc "Add" close)
      (dotnet:invoke dc "Add" tabs))
    (dotnet:invoke win "set_Title" "Settings")
    (dotnet:invoke win "set_Width" 600d0)
    (dotnet:invoke win "set_Height" 560d0)
    (dotnet:invoke win "set_WindowStartupLocation"
                   (dotnet:static "Avalonia.Controls.WindowStartupLocation" (if *window* "CenterOwner" "CenterScreen")))
    (dotnet:invoke win "set_Content" dock)
    (if *window* (dotnet:invoke win "ShowDialog" *window*) (dotnet:invoke win "Show"))))

;;; --- Recent Files -----------------------------------------------
(defun %recent-path ()
  (concatenate 'string
               (dotnet:static "System.Environment" "GetFolderPath"
                              (dotnet:static "System.Environment+SpecialFolder" "ApplicationData"))
               "/playa/recent.lisp"))
(defun %save-recent ()
  (ignore-errors
    (let ((path (%recent-path)))
      (dotnet:static "System.IO.Directory" "CreateDirectory"
                     (dotnet:static "System.IO.Path" "GetDirectoryName" path))
      (with-open-file (s path :direction :output :if-exists :supersede :if-does-not-exist :create)
        (write *recent* :stream s :readably t)))))
(defun %load-recent ()
  (ignore-errors
    (let ((path (%recent-path)))
      (when (%file-exists path)
        (let ((d (with-open-file (s path) (read s nil nil)))) (when (listp d) (setf *recent* d)))))))

(defun %add-recent (path)
  "Add to Recent Files (dedup, newest first, capped). Save/menu refresh happens in %commit-recent."
  (setf *recent* (cons path (remove path *recent* :test #'string=)))
  (when (> (length *recent*) *recent-max*) (setf *recent* (subseq *recent* 0 *recent-max*))))

(defun %commit-recent ()
  "Save *recent* and refresh the Recent Files menu + recent panel (call once after a batch add)."
  (%save-recent) (ignore-errors (%refresh-native-recent-menu)) (ignore-errors (%refresh-all-recent)))

;;; --- File association (Windows, per-user HKCU. No admin privileges needed) ------------
(defparameter *progid* "Playa.Document")

(defun %reg-set (path name value)
  (let* ((cu (dotnet:static "Microsoft.Win32.Registry" "CurrentUser"))
         (k  (dotnet:invoke cu "CreateSubKey" path)))
    (unwind-protect (dotnet:invoke k "SetValue" name value)
      (ignore-errors (dotnet:invoke k "Close")))))

(defun %assoc-key (ext) (format nil "Software\\Classes\\.~a\\OpenWithProgids" ext))

(defun %ensure-progid ()
  (let ((exe (dotnet:static "System.Environment" "ProcessPath")))
    (%reg-set (format nil "Software\\Classes\\~a" *progid*) "" "playa media")
    (%reg-set (format nil "Software\\Classes\\~a\\DefaultIcon" *progid*) "" (format nil "~a,0" exe))
    (%reg-set (format nil "Software\\Classes\\~a\\shell\\open\\command" *progid*) ""
              (format nil "\"~a\" \"%1\"" exe))))

(defun %assoc-registered-p (ext)
  "Whether EXT is currently associated with playa (*progid*)."
  (ignore-errors
    (dotnet:load-assembly "Microsoft.Win32.Registry")
    (let* ((cu (dotnet:static "Microsoft.Win32.Registry" "CurrentUser"))
           (k  (dotnet:invoke cu "OpenSubKey" (%assoc-key ext))))
      (when k
        (unwind-protect (not (null (dotnet:invoke k "GetValue" *progid*)))
          (ignore-errors (dotnet:invoke k "Close")))))))

(defun %assoc-register (&optional (exts *media-exts*))
  "Register EXTS into playa's OpenWithProgids (per-user). Does nothing if empty."
  (ignore-errors (dotnet:load-assembly "Microsoft.Win32.Registry"))
  (handler-case
      (when exts
        (%ensure-progid)
        (dolist (ext exts) (%reg-set (%assoc-key ext) *progid* "")))
    (error (e) (log-err "assoc-register" e))))

(defun %assoc-unregister (&optional (exts *media-exts*))
  "Unregister playa's association for EXTS."
  (ignore-errors (dotnet:load-assembly "Microsoft.Win32.Registry"))
  (dolist (ext exts)
    (ignore-errors
      (let* ((cu (dotnet:static "Microsoft.Win32.Registry" "CurrentUser"))
             (k  (dotnet:invoke cu "OpenSubKey" (%assoc-key ext) t)))   ; writable
        (when k
          (unwind-protect (ignore-errors (dotnet:invoke k "DeleteValue" *progid* nil))
            (ignore-errors (dotnet:invoke k "Close"))))))))

(defun %open-default-apps ()
  (ignore-errors
    (let ((psi (dotnet:new "System.Diagnostics.ProcessStartInfo")))
      (dotnet:invoke psi "set_FileName" "ms-settings:defaultapps")
      (dotnet:invoke psi "set_UseShellExecute" t)
      (dotnet:static "System.Diagnostics.Process" "Start" psi))))

;;; --- Help (About / Key list) -----------------------------------------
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
      (dotnet:invoke c "Add" (%about-text (format nil "Version ~a" (or (%asm-version "playa") "0.1"))))
      (dotnet:invoke c "Add" (%about-text "A split-tile video/music player built with dotcl + Avalonia + LibVLCSharp"))
      (dotnet:invoke c "Add" (%about-text "Copyright © 2026 SANO Masatoshi"))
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

;;; --- Menu bar (NativeMenu) ---------------------------------------------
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
  "Show the number being entered. Control-panel title (for audio-only) + on-video OSD (for fullscreen). If empty, revert to the track name."
  (let ((pane *selected-pane*))
    (when (and pane (pane-title pane))
      (ignore-errors
        (dotnet:invoke (pane-title pane) "set_Text"
                       (if (plusp (length *pending*))
                           (concatenate 'string "⌖ " *pending*)
                           (if (pane-source pane) (%basename (pane-source pane)) "(empty)")))))
    (when (and pane (plusp (length *pending*)))
      (%pane-osd pane (concatenate 'string "⌖ " *pending*) 3000))))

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
   (list :mute-all   "Mute all"      #'%toggle-mute-all "Shift+M")
   (list :ab-repeat  "A-B Repeat"    (lambda () (when (%sel) (%pane-ab-cycle (%sel)))) "R")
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
   (list :split-h    "Split left/right"        #'cmd-split-right "S")
   (list :split-v    "Split top/bottom"        #'cmd-split-down "Shift+S")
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

(defun %keymap-path ()
  (concatenate 'string
               (dotnet:static "System.Environment" "GetFolderPath"
                              (dotnet:static "System.Environment+SpecialFolder" "ApplicationData"))
               "/playa/keymap.lisp"))
(defun %save-keybinds ()
  (ignore-errors
    (let ((path (%keymap-path)))
      (dotnet:static "System.IO.Directory" "CreateDirectory"
                     (dotnet:static "System.IO.Path" "GetDirectoryName" path))
      (with-open-file (s path :direction :output :if-exists :supersede :if-does-not-exist :create)
        (write *keybinds* :stream s :readably t)))))
(defun %load-keybinds ()
  (ignore-errors
    (let ((path (%keymap-path)))
      (when (%file-exists path)
        (let ((d (with-open-file (s path) (read s nil nil)))) (when (listp d) (setf *keybinds* d))))))
  (%rebuild-keymap))

;;; --- Save/restore general settings (open-mode, etc.) -------------------------------
(defun %prefs-path ()
  (concatenate 'string
               (dotnet:static "System.Environment" "GetFolderPath"
                              (dotnet:static "System.Environment+SpecialFolder" "ApplicationData"))
               "/playa/prefs.lisp"))
(defun %save-prefs ()
  (ignore-errors
    (let ((path (%prefs-path)))
      (dotnet:static "System.IO.Directory" "CreateDirectory"
                     (dotnet:static "System.IO.Path" "GetDirectoryName" path))
      (with-open-file (s path :direction :output :if-exists :supersede :if-does-not-exist :create)
        (write (list :open-mode *open-mode*) :stream s :readably t)))))
(defun %load-prefs ()
  (ignore-errors
    (let ((path (%prefs-path)))
      (when (%file-exists path)
        (let ((d (with-open-file (s path) (read s nil nil))))
          (when (listp d)
            (let ((m (getf d :open-mode)))
              (when (member m '(:append :play)) (setf *open-mode* m)))))))))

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

;;; --- Save/restore session (geometry = split layout only. Contents are not restored) ----
(defun %session-path ()
  (concatenate 'string
               (dotnet:static "System.Environment" "GetFolderPath"
                              (dotnet:static "System.Environment+SpecialFolder" "ApplicationData"))
               "/playa/session.lisp"))

(defun %ser (node)
  "Serialize only the geometry of the split tree (leaves are :pane markers; contents are not saved)."
  (if (%split-p node)
      (list* :split (cadr node) (mapcar #'%ser (cddr node)))
      :pane))

(defun %save-session ()
  (ignore-errors
    (let ((path (%session-path)))
      (dotnet:static "System.IO.Directory" "CreateDirectory"
                     (dotnet:static "System.IO.Path" "GetDirectoryName" path))
      (with-open-file (s path :direction :output :if-exists :supersede :if-does-not-exist :create)
        (write (list :version 2 :tree (%ser *root*)) :stream s :readably t)))))

(defun %deser (s)
  "Restore the split tree from geometry. Leaves create new empty panes (the playlist is not restored)."
  (if (and (consp s) (eq (car s) :split))
      (list* :split (cadr s) (mapcar #'%deser (cddr s)))
      (make-player-pane)))

(defun %restore-tree ()
  "If a session file exists, restore and return the split tree. nil if none."
  (ignore-errors
    (let ((path (%session-path)))
      (when (%file-exists path)
        (let ((data (with-open-file (s path) (read s nil nil))))
          (when (and data (getf data :tree))
            (%deser (getf data :tree))))))))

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
