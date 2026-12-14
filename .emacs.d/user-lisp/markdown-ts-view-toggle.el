;;; markdown-ts-view-toggle.el --- Toggle markdown-ts-view-mode by read-only-mode -*- lexical-binding: t; -*-
;;; Commentary:
;; read-only-mode のキーで markdown-ts-view-mode と markdown-ts-mode を切り替える。
;;; Code:

(require 'markdown-ts-mode)

(defun markdown-ts-view-toggle ()
  "Switch between `markdown-ts-view-mode' and `markdown-ts-mode'."
  (interactive)
  (if (eq major-mode 'markdown-ts-view-mode)
      (progn
        (markdown-ts-mode)
        ;; buffer-read-only は major mode を変えても残る。
        (setq buffer-read-only (and buffer-file-name
                                    (not (file-writable-p buffer-file-name)))))
    (markdown-ts-view-mode)))

;; 閲覧と編集で余白を変えると、切り替えのたびに本文が左右にずれるため、両方に付ける。
;; margin では fringe の片側にしか余白を置けない。fringe を広げると bitmap (幅 8px) は
;; 中央に描かれるため、両側に 1 文字分ずつの余白ができる。
(defun markdown-ts-view-toggle--set-fringes ()
  "Widen the fringes of the current buffer to leave a margin on both sides."
  (let ((width (+ 8 (* 2 (frame-char-width)))))
    (setq-local left-fringe-width width right-fringe-width width))
  (dolist (w (get-buffer-window-list nil nil t))
    (set-window-fringes w left-fringe-width right-fringe-width)))

;; markdown-ts-view-mode は markdown-ts-mode-hook を実行しないため、両方に登録する。
(dolist (hook '(markdown-ts-mode-hook markdown-ts-view-mode-hook))
  (add-hook hook #'markdown-ts-view-toggle--set-fringes))

(dolist (map (list markdown-ts-mode-map markdown-ts-view-mode-map))
  (keymap-set map "<remap> <read-only-mode>" #'markdown-ts-view-toggle))

(provide 'markdown-ts-view-toggle)
;;; markdown-ts-view-toggle.el ends here
