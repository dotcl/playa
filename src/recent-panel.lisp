;;;; recent-panel.lisp — the shared Recent Files side panel.
;;;;
;;;; Split out of pane.lisp. Like the Playlist panel this is a single control for the
;;;; whole window that acts on the selected pane; *recent* itself is global state.
(in-package :playa)

;;; --- Recent Files side panel (inside pane, collapsible) ------------------
(defun %recent-open (pane i)
  "Open index i of *recent* in pane (following *open-mode*)."
  (let ((path (nth i *recent*)))
    (when (and path (%file-exists path))
      (setf *selected-pane* pane)
      (pane-feed-files pane (list path)))))

(defun %recent-remove (pane i)
  "Remove index i from *recent*, along with its history entry."
  (when (and (>= i 0) (< i (length *recent*)))
    (setf *recent* (append (subseq *recent* 0 i) (subseq *recent* (1+ i))))
    (ignore-errors (%save-recent) (%refresh-native-recent-menu))
    (setf (pane-recent-cursor pane) (max 0 (min (pane-recent-cursor pane) (max 0 (1- (length *recent*))))))
    (%refresh-all-recent)))

(defun %recent-clear (pane)
  (setf *recent* nil)
  (ignore-errors (%save-recent) (%refresh-native-recent-menu))
  (setf (pane-recent-cursor pane) 0)
  (%refresh-all-recent))

(defun %recent-row (pane i path cursor)
  "One Recent panel row: file name. Left-click to open. Right-click for Open / Remove from history."
  (let ((row   (dotnet:new "Avalonia.Controls.DockPanel"))
        (title (dotnet:new "Avalonia.Controls.TextBlock"))
        (menu  (dotnet:new "Avalonia.Controls.MenuFlyout")))
    (dotnet:invoke row "set_Background" (if cursor (brush "DarkSlateBlue") (brush "Transparent")))
    (dotnet:invoke title "set_Text" (%basename path))
    (dotnet:invoke title "set_FontSize" 11d0)
    (dotnet:invoke title "set_Foreground" (brush "Gainsboro"))
    (dotnet:invoke title "set_VerticalAlignment" (valign "Center"))
    (dotnet:invoke title "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 2d0 6d0 2d0))
    (dotnet:invoke title "set_TextTrimming" (dotnet:static "Avalonia.Media.TextTrimming" "CharacterEllipsis"))
    (flet ((mi (label fn)
             (let ((it (dotnet:new "Avalonia.Controls.MenuItem")))
               (dotnet:invoke it "set_Header" label)
               (dotnet:add-event it "Click" (lambda (s e) (declare (ignore s e)) (funcall fn)))
               (dotnet:invoke (dotnet:invoke menu "get_Items") "Add" it))))
      (mi "Open"               (lambda () (%recent-open pane i)))
      (mi "Remove from history" (lambda () (%recent-remove pane i))))
    (dotnet:add-event row "ContextRequested"
                      (lambda (s e) (declare (ignore s))
                        (ignore-errors (dotnet:invoke menu "ShowAt" row t))
                        (dotnet:invoke e "set_Handled" t)))
    (dotnet:add-event row "PointerPressed"
                      (lambda (s e) (declare (ignore s))
                        (when (ignore-errors
                                (dotnet:invoke (dotnet:invoke (dotnet:invoke e "GetCurrentPoint" row)
                                                              "get_Properties")
                                               "get_IsLeftButtonPressed"))
                          (%recent-open pane i))))
    (let ((c (dotnet:invoke row "get_Children"))) (dotnet:invoke c "Add" title))
    row))

(defun %refresh-recent-list (pane)
  "Rebuild the shared Recent rows from *recent* (highlight the focus cursor).
   The panel is shared, so only the selected pane draws into it; others are a no-op."
  (let ((stack *recent-list*))
    (when (and stack (eq pane *selected-pane*))
      (let ((kids (dotnet:invoke stack "get_Children")))
        (dotnet:invoke kids "Clear")
        (loop for path in *recent* for i from 0
              for cursor = (and *recent-focus* (= i (pane-recent-cursor pane)))
              do (dotnet:invoke kids "Add" (%recent-row pane i path cursor)))))))

(defun %refresh-all-recent ()
  "Recent content is global; refresh the shared panel against the selected pane."
  (when *selected-pane* (ignore-errors (%refresh-recent-list *selected-pane*))))

(defun %recent-bring-into-view (pane)
  (ignore-errors
    (let* ((kids (dotnet:invoke *recent-list* "get_Children"))
           (i    (pane-recent-cursor pane)))
      (when (and (>= i 0) (< i (dotnet:invoke kids "get_Count")))
        (dotnet:invoke (dotnet:invoke kids "get_Item" i) "BringIntoView")))))

(defun %recent-cursor-move (pane delta)
  (let ((n (length *recent*)))
    (when (plusp n)
      (setf (pane-recent-cursor pane) (max 0 (min (1- n) (+ (pane-recent-cursor pane) delta))))
      (%refresh-recent-list pane)
      (%recent-bring-into-view pane))))

(defun %toggle-recent (pane)
  "Show/hide the shared Recent panel for pane. Shown = focus ON (hjkl move the cursor, clears Playlist focus).
   Mutually exclusive with the Playlist panel."
  (let ((vis (not (ignore-errors (dotnet:invoke *recent-panel* "get_IsVisible")))))
    ;; the two side panels share the left edge: opening one closes the other.
    (ignore-errors (dotnet:invoke *pl-panel* "set_IsVisible" nil))
    (setf *pl-focus* nil)
    (ignore-errors (dotnet:invoke *recent-panel* "set_IsVisible" vis))
    (setf *recent-focus* vis)
    (when vis (setf (pane-recent-cursor pane) 0))
    (%refresh-recent-list pane)
    (%refresh-playlist pane)         ; clear the cursor display on the Playlist side
    (when vis (%recent-bring-into-view pane))))

(defun %build-recent-panel ()
  "The single shared \"Recent Files\" panel docked at the window's left. Hidden by default.
   Its content is the global *recent* list, identical regardless of which pane is selected."
  (let ((border (dotnet:new "Avalonia.Controls.Border"))
        (dock   (dotnet:new "Avalonia.Controls.DockPanel"))
        (header (dotnet:new "Avalonia.Controls.StackPanel"))
        (scroll (dotnet:new "Avalonia.Controls.ScrollViewer"))
        (stack  (dotnet:new "Avalonia.Controls.StackPanel")))
    (setf *recent-panel* border *recent-list* stack)
    (dotnet:invoke border "set_Width" 240d0)
    (dotnet:invoke border "set_IsVisible" nil)
    (let ((bg (dotnet:new "Avalonia.Media.SolidColorBrush")))
      (dotnet:invoke bg "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#202024"))
      (dotnet:invoke border "set_Background" bg))
    (dotnet:invoke border "set_BorderBrush" (brush "Gray"))
    (dotnet:invoke border "set_BorderThickness" (dotnet:new "Avalonia.Thickness" 0d0 0d0 1d0 0d0))
    (let ((ttl (dotnet:new "Avalonia.Controls.TextBlock")))
      (dotnet:invoke ttl "set_Text" "Recent Files")
      (dotnet:invoke ttl "set_FontWeight" (dotnet:static "Avalonia.Media.FontWeight" "Bold"))
      (dotnet:invoke ttl "set_Foreground" (brush "White"))
      (dotnet:invoke ttl "set_Margin" (dotnet:new "Avalonia.Thickness" 6d0 4d0 6d0 4d0))
      (dotnet:invoke header "set_Background"
                     (let ((b (dotnet:new "Avalonia.Media.SolidColorBrush")))
                       (dotnet:invoke b "set_Color" (dotnet:static "Avalonia.Media.Color" "Parse" "#2C2C32")) b))
      (dotnet:invoke (dotnet:invoke header "get_Children") "Add" ttl))
    (dotnet:static "Avalonia.Controls.DockPanel" "SetDock" header (dotnet:static "Avalonia.Controls.Dock" "Top"))
    (dotnet:invoke scroll "set_Content" stack)
    (let ((dc (dotnet:invoke dock "get_Children")))
      (dotnet:invoke dc "Add" header)
      (dotnet:invoke dc "Add" scroll))
    (dotnet:invoke border "set_Child" dock)
    (let ((pmenu (dotnet:new "Avalonia.Controls.MenuFlyout")))
      (flet ((mi (label fn)
               (let ((it (dotnet:new "Avalonia.Controls.MenuItem")))
                 (dotnet:invoke it "set_Header" label)
                 (dotnet:add-event it "Click" (lambda (s e) (declare (ignore s e)) (funcall fn)))
                 (dotnet:invoke (dotnet:invoke pmenu "get_Items") "Add" it))))
        (mi "Clear history" (lambda () (when (%sel) (%recent-clear (%sel)))))
        (mi "Close"         (lambda () (when (%sel) (%toggle-recent (%sel))))))
      (dotnet:add-event border "ContextRequested"
                        (lambda (s e) (declare (ignore s))
                          (ignore-errors (dotnet:invoke pmenu "ShowAt" border t))
                          (dotnet:invoke e "set_Handled" t))))
    border))
