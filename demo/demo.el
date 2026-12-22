;;; demo.el --- Play the features of flashtex.el, for recording  -*- lexical-binding: t; -*-

;;; Commentary:

;; emacs -Q -l demo/demo.el opens a copy of demo/demo.tex with a live
;; preview.  Place the viewer beside Emacs, start the screen recorder, and
;; M-x flashtex-demo plays a scene: it resets the document, names the scene
;; in the header line, and types and moves as a person would, through the
;; command loop, so the previews react as they do in use.  C-g stops it.
;;
;; The viewer's own keys (search with /, Ctrl+click) need a person: a scene
;; here cannot press keys in another window.

;;; Code:

(require 'cl-lib)
(load (expand-file-name "../flashtex.el" (file-name-directory (or load-file-name buffer-file-name)))
      nil t)
(declare-function flashtex-mode "flashtex")
(declare-function flashtex-preview-mode "flashtex")

(defvar flashtex-demo-typing-delay 0.06
  "Seconds between the characters a scene types.")

(defconst flashtex-demo--source
  (expand-file-name "demo.tex" (file-name-directory (or load-file-name buffer-file-name)))
  "The demo document; scenes play on a copy of it.")

(defconst flashtex-demo-scenes
  '((typing
     "Typing: the viewer follows every keystroke"
     (find "drawn in Figure~\\ref{fig:modes}.")
     (type " The fundamental mode, $n = 1$, has no node between the ends.")
     (pause 3))
    (forward-search
     "C-c C-v shows the text at point in the viewer"
     (find "Section~\\ref{sec:waves} has") (keys "C-c C-v") (pause 2.5)
     (find "\\omega_n^2") (keys "C-c C-v") (pause 2.5)
     (find "Waves on a") (keys "C-c C-v") (pause 2.5))
    (formulas
     "flashtex-preview-mode: the formulas typeset in the buffer"
     (do (flashtex-preview-mode 1)) (pause 3)
     (find "c k_n") (pause 1.5)
     (type " = n\\pi c/L") (pause 1.5)
     (find "drawn in") (pause 1.5)
     (find "\\mu L \\omega_n^2") (pause 1)
     (type " = \\frac{\\pi^2 n^2 T}{4 L}") (pause 1.5)
     (find "Section~") (pause 3))
    (figures
     "Figures, typeset in the buffer too"
     (do (flashtex-preview-mode 1)) (pause 3)
     (find "fixed at both ends") (pause 1)
     (type ", plucked at a quarter") (pause 1.5)
     (find "\\section{Energy}") (pause 3))
    (document
     "C-c C-x t: the whole document typeset, but for the paragraph at point"
     (do (flashtex-preview-mode 1)) (pause 2)
     (keys "C-c C-x") (pause 2) (keys "t") (pause 2.5) (keys "C-g") (pause 1)
     (find "drawn in Figure~\\ref{fig:modes}.") (pause 1.5)
     (type " Higher modes have more nodes.") (pause 1)
     (find "\\end{figure}\n") (pause 3))
    (references
     "References and citations, as the document numbers them"
     (do (flashtex-preview-mode 1)) (pause 2)
     (do (flashtex-preview-toggle 'references))
     (do (flashtex-preview-toggle 'citations)) (pause 3)
     (find "drawn in Figure~\\ref{fig:modes}.")
     (type " Lamport explains the rest~\\cite{lamport}.") (pause 1.5)
     (find "\\end{figure}\n") (pause 3))
    (scale
     "The images follow the size of the text"
     (do (flashtex-preview-mode 1)) (pause 2)
     (do (flashtex-preview-toggle 'text)) (pause 3)
     (keys "C-x C-=") (pause 2) (keys "C-x C-=") (pause 2.5) (keys "C-x C-0") (pause 2.5)))
  "The scenes: (NAME CAPTION STEP...).  A step is (find STRING), which
puts point after STRING, (type STRING), (keys KEYS), (pause SECONDS) or
(do FORM).")

(defvar flashtex-demo--buffer nil
  "The buffer the scenes play in.")

(defvar flashtex-demo--timer nil
  "The timer of the next step.")

(defun flashtex-demo--reset ()
  "Put the demo buffer back to the demo document, without previews."
  (with-current-buffer flashtex-demo--buffer
    (flashtex-preview-mode -1)
    (kill-local-variable 'flashtex-preview-kinds)
    (text-scale-set 0)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert-file-contents flashtex-demo--source))
    (set-buffer-modified-p nil)
    (goto-char (point-min))
    (setq header-line-format nil)))

(defun flashtex-demo--steps (steps)
  "STEPS with each (type STRING) split into a step per character."
  (cl-loop for step in steps
           if (eq (car step) 'type)
           append (mapcar (lambda (c) (list 'char c)) (nth 1 step))
           else collect step))

(defun flashtex-demo--play (steps)
  "Play the first of STEPS, and the rest after it."
  (setq flashtex-demo--timer nil)
  (when steps
    (with-current-buffer flashtex-demo--buffer
      (let ((step (car steps)) (delay 0))
        (pcase step
          (`(find ,string)
           (goto-char (point-min))
           (search-forward string)
           (recenter)
           (run-hooks 'post-command-hook)
           (setq delay 0.8))
          (`(char ,c)
           (execute-kbd-macro (vector c))
           (setq delay flashtex-demo-typing-delay))
          (`(keys ,keys) (execute-kbd-macro (kbd keys)))
          (`(pause ,seconds) (setq delay seconds))
          (`(do ,form) (eval form t)))
        (setq flashtex-demo--timer
              (run-with-timer delay nil #'flashtex-demo--play (cdr steps)))))))

(defun flashtex-demo-stop ()
  "Stop the scene that plays."
  (interactive)
  (when flashtex-demo--timer
    (cancel-timer flashtex-demo--timer)
    (setq flashtex-demo--timer nil)))

(defun flashtex-demo (name)
  "Play the scene NAME of `flashtex-demo-scenes'."
  (interactive (list (intern (completing-read "Scene: " flashtex-demo-scenes nil t))))
  (flashtex-demo-stop)
  (pcase-let ((`(,caption . ,steps) (alist-get name flashtex-demo-scenes)))
    (flashtex-demo--reset)
    (switch-to-buffer flashtex-demo--buffer)
    (setq header-line-format (propertize (concat " " caption) 'face 'bold))
    (flashtex-demo--play (cons '(pause 3) (flashtex-demo--steps steps)))))

(let* ((dir (make-temp-file "flashtex-demo-" t))
       (file (expand-file-name "demo.tex" dir)))
  (copy-file flashtex-demo--source file)
  (setq flashtex-demo--buffer (find-file file))
  (delete-other-windows)
  (flashtex-mode 1))

;;; demo.el ends here
