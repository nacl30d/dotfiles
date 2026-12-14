;;; markdown-ts-html-range-fix.el --- Make html_tag ranges of markdown-ts-mode local -*- lexical-binding: t; -*-
;;; Commentary:
;; Workaround for bug#81334: https://debbugs.gnu.org/81334
;; markdown-inline 内の html_tag を埋め込む range に :local t がなく、range の更新が
;; インライン要素数の 2 乗に比例する。master では修正済みのため、Emacs 32 に上げたら
;; このファイルと init.el の require を削除する。
;;; Code:

(require 'markdown-ts-mode)

(defun markdown-ts-html-range-fix--localize ()
  "Mark the html ranges in `treesit-range-settings' as local."
  (setq-local treesit-range-settings
              (mapcar (pcase-lambda (`(,query ,embed ,local . ,rest))
                        `(,query ,embed ,(or local (eq embed 'html)) . ,rest))
                      treesit-range-settings)))

;; markdown-ts-view-mode は markdown-ts-mode-hook を実行しないため、両方に登録する。
(dolist (hook '(markdown-ts-mode-hook markdown-ts-view-mode-hook))
  (add-hook hook #'markdown-ts-html-range-fix--localize))

(provide 'markdown-ts-html-range-fix)
;;; markdown-ts-html-range-fix.el ends here
