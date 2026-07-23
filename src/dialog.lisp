;;;; dialog.lisp — native file / folder pickers, driven straight from Lisp.
;;;;
;;;; Split out of app.lisp and loaded before command.lisp, whose *commands* table
;;;; takes #'%open-file-dialog at load time.
;;;;
;;;; Avalonia's StorageProvider is called directly -- no C# shim. OpenFilePickerAsync
;;;; returns Task<IReadOnlyList<IStorageFile>>, so a three-level nested
;;;; Action<Task<...>> continuation is attached to its completion (composable with
;;;; make-delegate = verified).
(in-package :playa)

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
