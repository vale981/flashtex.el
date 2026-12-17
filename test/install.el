;;; install.el --- Install the programs with `flashtex-install'  -*- lexical-binding: t; -*-

;; emacs --batch -l test/install.el installs flashtex-host and flashtex-viewer
;; into `flashtex-install-directory', as a user without them would from
;; Emacs.  FLASHTEX_INSTALL=build builds them from source instead of
;; downloading the release; FLASHTEX_RELEASE_URL overrides
;; `flashtex-release-url'.  Exits with 1 when the installation fails.

(load (expand-file-name "../flashtex.el" (file-name-directory load-file-name)) nil t)

(when-let* ((url (getenv "FLASHTEX_RELEASE_URL"))
            ((not (string-empty-p url))))
  (setq flashtex-release-url url))

(let ((build (equal (getenv "FLASHTEX_INSTALL") "build"))
      result)
  (message "Missing before: %S; problems: %S" (flashtex--missing) (flashtex--install-problems build))
  (flashtex-install build (lambda () (setq result 'ok)))
  (when-let* ((buffer (get-buffer "*flashtex-install*")))
    (with-current-buffer buffer
      (add-hook 'compilation-finish-functions
                (lambda (_buffer status)
                  (unless (string-prefix-p "finished" status) (setq result 'failed)))
                nil t)))
  (while (not result) (accept-process-output nil 1))
  (when (and (not (eq result 'ok)) (get-buffer "*flashtex-install*"))
    (message "%s" (with-current-buffer "*flashtex-install*"
                    (buffer-substring (max 1 (- (point-max) 3000)) (point-max)))))
  (message "Missing after: %S" (flashtex--missing))
  (kill-emacs (if (and (eq result 'ok) (null (flashtex--missing))) 0 1)))
