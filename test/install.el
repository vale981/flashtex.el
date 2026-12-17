;;; install.el --- Install the programs with `flashtex-install'  -*- lexical-binding: t; -*-

;; emacs --batch -l test/install.el builds and installs flashtex-host and
;; flashtex-viewer into `flashtex-install-directory', as a user without them
;; would from Emacs.  Exits with 1 when that fails.

(load (expand-file-name "../flashtex.el" (file-name-directory load-file-name)) nil t)

(let (result)
  (message "Missing before: %S; problems: %S" (flashtex--missing) (flashtex--install-problems))
  (flashtex-install (lambda () (setq result 'ok)))
  (with-current-buffer "*flashtex-install*"
    (add-hook 'compilation-finish-functions
              (lambda (_buffer status)
                (unless (string-prefix-p "finished" status) (setq result 'failed)))
              nil t))
  (while (not result) (accept-process-output nil 1))
  (unless (eq result 'ok)
    (message "%s" (with-current-buffer "*flashtex-install*"
                    (buffer-substring (max 1 (- (point-max) 3000)) (point-max)))))
  (message "Missing after: %S" (flashtex--missing))
  (kill-emacs (if (and (eq result 'ok) (null (flashtex--missing))) 0 1)))
