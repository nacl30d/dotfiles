;;; markdown-ts-cjk-fix.el --- Align markdown-ts-mode tables by display width -*- lexical-binding: t; -*-
;;; Commentary:
;; Workaround for bug#81771: https://debbugs.gnu.org/81771
;; upstream で修正されたらこのファイルと init.el の use-package を削除する。
;;; Code:

(require 'cl-lib)
(require 'find-func)
(require 'markdown-ts-mode)

(defun markdown-ts-cjk-fix--table-align-cell (text width align)
  "Return TEXT padded to display WIDTH aligned using ALIGN."
  (let* ((pad (max 0 (- width (string-width text))))
         (left (pcase align ('center (/ pad 2)) ('right pad) (_ 0))))
    (concat (make-string left ?\s) text (make-string (- pad left) ?\s))))

(advice-add 'markdown-ts--table-align-cell :override
            #'markdown-ts-cjk-fix--table-align-cell)

;; 列幅計算は関数内に直書きされていて advice では差し替えられない。
;; defun を丸ごと複製すると upstream の他の修正を取り込めなくなるため、
;; ソースの defun を読み、(length text) を (string-width text) に置換して再定義する。
;; find-function-search-for-symbol は .el.gz を jka-compr (外部 gzip) で開くため約 150ms
;; かかる。組み込みの zlib で展開すると約 4ms で済む。
(defun markdown-ts-cjk-fix--read-defun (symbol)
  "Return the form defining SYMBOL in the source of markdown-ts-mode."
  (let ((file (find-library-name "markdown-ts-mode")))
    (with-temp-buffer
      (if (and (string-suffix-p ".gz" file) (zlib-available-p))
          (progn
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (zlib-decompress-region (point-min) (point-max))
            (set-buffer-multibyte t)
            (decode-coding-region (point-min) (point-max) 'utf-8))
        (let ((jka-compr-verbose nil))
          (insert-file-contents file)))
      (goto-char (point-min))
      (re-search-forward (format "^(defun %s\\_>" (regexp-quote (symbol-name symbol))))
      (goto-char (match-beginning 0))
      (read (current-buffer)))))

(let* ((form (markdown-ts-cjk-fix--read-defun 'markdown-ts-table-align-table))
       (patched (cl-subst '(string-width text) '(length text) form :test #'equal)))
  (if (equal form patched)
      (display-warning 'markdown-ts-cjk-fix
                       "置換対象が見つからない。upstream で修正済みか実装が変わった可能性がある")
    (eval patched t)))

(provide 'markdown-ts-cjk-fix)
;;; markdown-ts-cjk-fix.el ends here
