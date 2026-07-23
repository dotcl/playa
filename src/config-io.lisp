;;;; config-io.lisp — everything playa persists between runs.
;;;;
;;;; Split out of app.lisp so the shape of each stored file is visible in one place:
;;;; recent files, general preferences, and the session (split geometry only -- pane
;;;; contents are deliberately not restored). Key bindings live in command.lisp next
;;;; to the table they override, and per-file metadata in meta.lisp.
;;;; All of these go through %read-state / %write-state (util.lisp).
(in-package :playa)

;;; --- Recent Files -----------------------------------------------
(defun %save-recent ()
  (%write-state "recent.lisp" *recent*))
(defun %load-recent ()
  (let ((d (%read-state "recent.lisp")))
    (when (listp d) (setf *recent* d))))

(defun %add-recent (path)
  "Add to Recent Files (dedup, newest first, capped). Save/menu refresh happens in %commit-recent."
  (setf *recent* (cons path (remove path *recent* :test #'string=)))
  (when (> (length *recent*) *recent-max*) (setf *recent* (subseq *recent* 0 *recent-max*))))

(defun %commit-recent ()
  "Save *recent* and refresh the Recent Files menu + recent panel (call once after a batch add)."
  (%save-recent) (ignore-errors (%refresh-native-recent-menu)) (ignore-errors (%refresh-all-recent)))


;;; --- Save/restore general settings (open-mode, etc.) -------------------------------
(defun %save-prefs ()
  (%write-state "prefs.lisp" (list :open-mode *open-mode*)))
(defun %load-prefs ()
  (let ((d (%read-state "prefs.lisp")))
    (when (listp d)
      (let ((m (getf d :open-mode)))
        (when (member m '(:append :play)) (setf *open-mode* m))))))

;;; --- Save/restore session (geometry = split layout only. Contents are not restored) ----
(defun %ser (node)
  "Serialize only the geometry of the split tree (leaves are :pane markers; contents are not saved)."
  (if (%split-p node)
      (list* :split (cadr node) (mapcar #'%ser (cddr node)))
      :pane))

(defun %save-session ()
  (%write-state "session.lisp" (list :version 2 :tree (%ser *root*))))

(defun %deser (s)
  "Restore the split tree from geometry. Leaves create new empty panes (the playlist is not restored)."
  (if (and (consp s) (eq (car s) :split))
      (list* :split (cadr s) (mapcar #'%deser (cddr s)))
      (make-player-pane)))

(defun %restore-tree ()
  "If a session file exists, restore and return the split tree. nil if none."
  (handler-case
      (let ((data (%read-state "session.lisp")))
        (when (and (consp data) (getf data :tree))
          (%deser (getf data :tree))))
    (error (e) (log-err "restore-tree" e) nil)))
