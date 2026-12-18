;;; braidfs.el --- Collaborative editing over braidfs  -*- lexical-binding: t -*-

(provide 'braidfs)
(require 'filenotify)

;; braidfs collab mode lets you edit files in ~/http while other people
;; edit them too.  Saving a buffer merges your edits with everyone else's,
;; through the braidfs daemon, and then loads the merged text.
;;
;; Whenever we read a file, we ask the daemon which version its text is.
;; When you save, we send that version with your text, and the daemon
;; merges the edits you made since then with everyone else's.

;; You can customize this with M-x customize-variable RET braidfs-binary-location
(defcustom braidfs-binary-location nil
  "Location of bin/braidfs on your filesystem, or nil to look for it on
the PATH that your shell sets up."
  :type '(choice (const nil) string)
  :group 'braidfs)

(defvar braidfs--cached-shell-path nil)

(defun braidfs--shell-path (&optional refresh)
  "Return the PATH that your shell sets up, which is where version
managers like nvm put braidfs and node.  Emacs often runs without it,
as when it starts as a daemon."
  (when (or refresh (not braidfs--cached-shell-path))
    ;; Ask an interactive shell, since that's what reads ~/.bashrc
    (setq braidfs--cached-shell-path
          (with-temp-buffer
            (call-process (or (getenv "SHELL") "/bin/sh") nil '(t nil) nil
                          "-ic" "echo $PATH")
            ;; Take the last line, after anything the shell's startup printed
            (car (last (split-string (buffer-string) "\n" t))))))
  (or braidfs--cached-shell-path (getenv "PATH")))

(defun braidfs--process-environment ()
  "Return the environment to run braidfs in, with your shell's PATH, so
that braidfs can find node."
  (cons (concat "PATH=" (braidfs--shell-path)) process-environment))

(defun braidfs-binary ()
  "Return the path to the `braidfs' executable, or nil if not found."
  (or braidfs-binary-location
      (let ((exec-path (split-string (braidfs--shell-path) path-separator t)))
        (executable-find "braidfs"))))

(defvar-local braidfs-version nil
  "The version of the text that you started editing, as the braidfs daemon
names it.  It's nil until you start editing, or if the daemon didn't
know the text.")

(defvar-local braidfs--watch nil
  "The file-notify watch on the buffer's file.")

(defvar braidfs--loading-file nil
  "Whether we're loading a file's new text into its buffer.")

(defun braidfs-file-in-http-dir-p (&optional filename)
  "Check if FILENAME is within the ~/http directory and doesn't contain #."
  (let ((filename (or filename (buffer-file-name))))
    (and filename
         (string-prefix-p (expand-file-name "~/http/")
                          (expand-file-name filename))
         (not (string-match-p "#" filename)))))

(defun braidfs--collab-buffer-p ()
  "Check whether saving this buffer will merge, because the daemon knows
the version you started editing."
  (and (braidfs-file-in-http-dir-p) braidfs-version))

(defun braidfs--run-on-text (&rest args)
  "Run braidfs with ARGS, giving it the buffer's text.  Return what it
printed if it succeeded, or signal an error with what it printed."
  (let ((process-environment (braidfs--process-environment))
        (text-buffer (current-buffer)))
    (with-temp-buffer
      (insert (with-current-buffer text-buffer
                (save-restriction
                  (widen)
                  (buffer-substring-no-properties (point-min) (point-max)))))
      (let* ((coding-system-for-write 'utf-8)
             (coding-system-for-read 'utf-8)
             (exit-code (apply #'call-process-region
                               (point-min) (point-max) (braidfs-binary)
                               t '(t nil) nil args))
             (output (string-trim (buffer-string))))
        (unless (eql exit-code 0)
          (error "%s" output))
        output))))

;; This runs when a file is visited
(defun braidfs--visit ()
  "Start tracking a file in ~/http, and sync it if it isn't there yet."
  (when (braidfs-file-in-http-dir-p)
    ;; Show other people's edits the moment braidfs writes them
    (braidfs--watch-file)

    ;; If you undo back to the saved text, auto-revert loads the changes
    ;; we skipped while you were editing
    (auto-revert-mode 1)

    ;; Once the file arrives, reverting the buffer starts watching it
    (unless (file-exists-p (buffer-file-name))
      (braidfs-sync-file (buffer-file-name)))))

;; This runs after a buffer is reverted
(defun braidfs--reverted ()
  "Forget the version of the old text, and watch the file."
  (when (braidfs-file-in-http-dir-p)
    (setq braidfs-version nil)
    (braidfs--watch-file)))

(defun braidfs--watch-file ()
  "Watch the buffer's file, to load its text each time braidfs writes it."
  ;; A file that's still syncing may not have a directory to watch yet
  (unless (or braidfs--watch (not (file-exists-p (buffer-file-name))))
    (let ((buffer (current-buffer)))
      (setq braidfs--watch
            (file-notify-add-watch (buffer-file-name) '(change)
                                   (lambda (_event)
                                     (braidfs--load-file buffer))))
      (add-hook 'kill-buffer-hook #'braidfs--unwatch-file nil t))))

(defun braidfs--unwatch-file ()
  "Stop watching the buffer's file."
  (when braidfs--watch
    (file-notify-rm-watch braidfs--watch)
    (setq braidfs--watch nil)))

;; This runs each time the file changes
(defun braidfs--load-file (buffer)
  "Load the file's new text into BUFFER, unless you're editing it."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and
             ;; Leave your unsaved edits alone
             (not (buffer-modified-p))
             ;; Skip the changes we've already loaded
             (not (verify-visited-file-modtime))
             (file-exists-p (buffer-file-name)))
        (let ((file (buffer-file-name))
              (coding buffer-file-coding-system)
              (new-text (generate-new-buffer " *braidfs-new-text*")))
          (unwind-protect
              (let ((modtime (file-attribute-modification-time
                              (file-attributes file))))
                ;; Read the new text
                (with-current-buffer new-text
                  (let ((coding-system-for-read coding))
                    (insert-file-contents file)))

                ;; Record the file's time first, so Emacs doesn't ask
                ;; whether to edit a buffer whose file changed
                (set-visited-file-modtime modtime)

                ;; Change only the text that differs, so point and windows
                ;; stay put.  This isn't an edit to make a lock file for,
                ;; or to learn a version for.
                (let ((braidfs--loading-file t)
                      (create-lockfiles nil)
                      (inhibit-read-only t))
                  (save-restriction
                    (widen)
                    (replace-buffer-contents new-text)))
                (set-buffer-modified-p nil)
                (setq braidfs-version nil))
            (kill-buffer new-text)))))))

;; This runs before each change to any buffer
(defun braidfs--before-change (_start _end)
  "When you start editing a buffer, learn which version its text is."
  (when (and (not braidfs-version)
             (not braidfs--loading-file)
             (not (buffer-modified-p))
             (braidfs-file-in-http-dir-p))
    ;; If the daemon doesn't know this text, we have no version
    (setq braidfs-version
          (ignore-errors
            (braidfs--run-on-text "editing"
                                  (expand-file-name (buffer-file-name)))))))

;; This runs from `write-file-functions' when you save
(defun braidfs--save ()
  "Save the buffer by merging its edits with everyone else's.  Return t
when it's saved, or nil to let Emacs write the file itself."
  (when (braidfs-file-in-http-dir-p)
    (if (not braidfs-version)
        ;; The daemon doesn't know what this text was, so it can't merge
        (progn
          (message "braidfs: saving %s without merging, since the daemon didn't know its version"
                   (buffer-file-name))
          nil)

      ;; Send the daemon our version and text, and it merges our edits
      ;; with everyone else's, and writes the result to the file
      (condition-case err
          (braidfs--run-on-text "edited" (expand-file-name (buffer-file-name))
                                braidfs-version)
        ;; If it failed, keep the edits in the buffer, and don't save
        (error (user-error "braidfs couldn't merge your edits, which are still in the buffer: %s"
                           (error-message-string err))))

      ;; Load the merged text
      (let ((inhibit-message t))
        (revert-buffer t t t))
      (message "braidfs: synced %s" (buffer-file-name))

      ;; Tell Emacs that we saved the file
      t)))

;; This runs around `save-buffer'
(defun braidfs--before-save (original-fun &rest args)
  "Save without asking whether to overwrite other people's changes to
the file, since saving merges them."
  (if (not (braidfs--collab-buffer-p))
      (apply original-fun args)
    (set-visited-file-modtime)
    ;; Skip the "Saving file..." message, since we say when it's synced
    (let ((save-silently t))
      (apply original-fun args))))

;; This runs around `ask-user-about-supersession-threat', when you start
;; editing a buffer whose file changed after we read it
(defun braidfs--allow-edit-of-changed-file (original-fun filename)
  "Let you edit without asking, since saving merges the changes."
  (unless (and (braidfs-file-in-http-dir-p)
               ;; We learn the version of a buffer you haven't edited yet
               ;; right after this, when the edit begins
               (or braidfs-version (not (buffer-modified-p))))
    (funcall original-fun filename)))

(defun braidfs--url (filename)
  "Compute the URL that braidfs syncs FILENAME in ~/http with."
  (concat "https://" (file-relative-name filename "~/http/")))

(defun braidfs--run (&rest args)
  "Run braidfs with ARGS, and show what it printed."
  ;; Run it from ~, since a new file's directory may not exist yet
  (let ((default-directory (expand-file-name "~/"))
        (process-environment (braidfs--process-environment)))
    (with-temp-buffer
      (apply #'call-process (braidfs-binary) nil t nil args)
      (message "braidfs: %s" (string-trim (buffer-string))))))

(defun braidfs-sync-file (&optional filename)
  (interactive)
  (setq filename (or filename (buffer-file-name)))
  (let* ((original-buffer (current-buffer))
         (start-time (current-time))
         (timer-info (list nil)))  ; Use a list to store timer reference
    (braidfs--run "sync" (braidfs--url filename))
    ;; We expect the file to appear soon, so check for it
    (setcar timer-info
            (run-with-timer
             0.1 0.1  ; Start after 0.1s, repeat every 0.1s
             (lambda (info start filename orig-buf)
               (let ((timer (car info)))
                 (cond
                  ;; Check if 5 seconds have elapsed
                  ((> (float-time (time-subtract (current-time) start)) 5.0)
                   (cancel-timer timer))
                  ;; Check if file exists and has content
                  ((and (file-exists-p filename)
                        (> (file-attribute-size (file-attributes filename)) 0))
                   (cancel-timer timer)
                   ;; Revert the original buffer
                   (when (buffer-live-p orig-buf)
                     (with-current-buffer orig-buf
                       (revert-buffer t t t)))))))
             timer-info start-time filename original-buffer))))

(defun braidfs-unsync-file (&optional filename)
  (interactive)
  (setq filename (or filename (buffer-file-name)))
  (braidfs--run "unsync" (braidfs--url filename)))

(defun braidfs-enable-collab ()
  "Enables conflict-free collaborative editing in emacs over braidfs."
  (interactive)

  ;; Read your shell's PATH again, in case you've just installed braidfs
  (braidfs--shell-path t)

  (if (not (braidfs-binary))
      ;; Bail out if the `braidfs' executable can't be found, since every
      ;; braidfs command we run would otherwise fail on each edit and save.
      (message (concat "braidfs: FAILED -- "
                       "the `braidfs' executable was not found. "
                       "Make sure braidfs is installed on your $PATH "
                       "(and/or set M-x customize-variable braidfs-binary-location), "
                       "then re-run M-x braidfs-enable-collab."))

    ;; Add hooks and advice
    (add-hook 'find-file-hook #'braidfs--visit)
    (add-hook 'after-revert-hook #'braidfs--reverted)
    (add-hook 'before-change-functions #'braidfs--before-change)
    (add-hook 'write-file-functions #'braidfs--save)
    (advice-add 'save-buffer :around #'braidfs--before-save)
    (advice-add 'ask-user-about-supersession-threat
                :around #'braidfs--allow-edit-of-changed-file)

    ;; Start tracking the files that are already open
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (braidfs-file-in-http-dir-p)
          (if (buffer-modified-p)
              ;; Its unsaved edits may have started from text we never saw
              (setq braidfs-version nil)
            (braidfs--visit)))))))

(defun braidfs-disable-collab ()
  "Disables conflict-free collaborative editing in emacs over braidfs."
  (interactive)

  ;; Remove hooks and advice
  (remove-hook 'find-file-hook #'braidfs--visit)
  (remove-hook 'after-revert-hook #'braidfs--reverted)
  (remove-hook 'before-change-functions #'braidfs--before-change)
  (remove-hook 'write-file-functions #'braidfs--save)
  (advice-remove 'save-buffer #'braidfs--before-save)
  (advice-remove 'ask-user-about-supersession-threat
                 #'braidfs--allow-edit-of-changed-file)

  ;; Stop watching files, and forget what we knew about them
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (braidfs--unwatch-file)
      (setq braidfs-version nil))))


;; Love news feed.  Love news feed.  Love news feed.
;; https://x.com/toomim/status/1901508275528487348


(braidfs-enable-collab)
