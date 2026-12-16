;;; markdown-ts-view-table.el --- Render pipe tables in markdown-ts-view-mode -*- lexical-binding: t; -*-
;;; Commentary:
;; markdown-ts-view-mode は表を生の Markdown のまま表示し、セル内の装飾記号も隠さない。
;; 各行に display 付きの overlay を重ね、罫線で描いた表に置き換える。
;;; Code:

(require 'markdown-ts-mode)
(require 'subr-x)
(require 'cl-lib)
(require 'kinsoku)

(defcustom markdown-ts-view-table-hscroll-step 3
  "Columns a table moves per horizontal wheel event."
  :type 'natnum
  :group 'markdown-ts)

(defcustom markdown-ts-view-table-min-column-width 20
  "Narrowest width a column is shrunk to when wrapping cells.
A column is also kept as wide as its longest word, and a column
narrower than this from the start keeps its own width.  Tables that
still do not fit are truncated and scrolled horizontally."
  :type 'natnum
  :group 'markdown-ts)

(defcustom markdown-ts-view-table-row-padding 1
  "Blank lines drawn above and below the cells of each row."
  :type 'natnum
  :group 'markdown-ts)

(defvar-local markdown-ts-view-table--tables nil
  "Rendered tables as `markdown-ts-view-table--tbl' records.")
(defvar-local markdown-ts-view-table--offsets nil
  "Alist of (TABLE-START . COLUMNS) scrolled horizontally per table.")
(defvar-local markdown-ts-view-table--laid-out-width 'none
  "Column limit of the last layout of all tables, to skip identical relayouts.")
(defvar-local markdown-ts-view-table--timer nil)

;; 日本語環境の char-width-table は罫線文字と "…" (East Asian Ambiguous) を 2 桁と
;; 数えるが、Firge では 1 桁幅で描かれる。Emacs 全体の表を書き換えると org-table 等の
;; 表示まで変わるため、このファイルの幅計算の間だけ束縛する。
;; truncate-string-pixelwise は選択中のウィンドウを作業バッファに差し替えて測るため、
;; ここからの呼び出しでは切り詰めずに返すことがあった。
(defconst markdown-ts-view-table--char-width-table
  (let ((table (copy-sequence char-width-table)))
    (set-char-table-range table '(#x2500 . #x257f) 1)
    (aset table ?… 1)
    table))

(defmacro markdown-ts-view-table--with-widths (&rest body)
  `(let ((char-width-table markdown-ts-view-table--char-width-table))
     ,@body))

(defun markdown-ts-view-table--clear ()
  (dolist (tbl markdown-ts-view-table--tables)
    (dolist (row (markdown-ts-view-table--tbl-rows tbl))
      (delete-overlay (car row)))
    (mapc #'delete-overlay (markdown-ts-view-table--tbl-segments tbl)))
  (setq markdown-ts-view-table--tables nil
        markdown-ts-view-table--laid-out-width 'none))

;;;; Cell rendering

;; 表のセル内は markdown-inline の font-lock が効かないため、セルを自前で描く。
;; セルを段落として並べた一時バッファで upstream の font-lock を流用する方法は、
;; 段落ごとに local parser が作られ、parser の生成に 1 個約 2.7ms かかるため
;; 2,400 セルの文書で 8 秒以上止まった。parser を 1 個だけ作り、使い回す。
(defvar markdown-ts-view-table--work-buffer nil)

(defun markdown-ts-view-table--work-buffer ()
  (unless (buffer-live-p markdown-ts-view-table--work-buffer)
    (setq markdown-ts-view-table--work-buffer
          (generate-new-buffer " *markdown-ts-view-table*" t))
    (with-current-buffer markdown-ts-view-table--work-buffer
      (treesit-parser-create 'markdown-inline)))
  markdown-ts-view-table--work-buffer)

(defvar markdown-ts-view-table--source-buffer nil
  "Buffer whose tables are being rendered, for resolving reference links.")

(defun markdown-ts-view-table--link-url (node)
  "Return the URL of link NODE in the work buffer."
  (if-let* ((dest (treesit-search-subtree node "\\`link_destination\\'" nil nil 1)))
      (treesit-node-text dest t)
    ;; 参照定義は作業バッファにないため、元の文書で解決する。
    (let* ((label-node (or (treesit-search-subtree node "\\`link_label\\'" nil nil 1)
                           (treesit-search-subtree node "\\`link_text\\'" nil nil 1)))
           (label (string-trim (treesit-node-text label-node t) "\\[" "\\]")))
      (or (with-current-buffer markdown-ts-view-table--source-buffer
            (markdown-ts--resolve-link-ref label))
          label))))

(defun markdown-ts-view-table--style (node)
  "Add faces and hide markup in the current buffer for inline NODE."
  (let ((beg (treesit-node-start node))
        (end (treesit-node-end node))
        (children t))
    (pcase (treesit-node-type node)
      ((or "emphasis_delimiter" "code_span_delimiter")
       (put-text-property beg end 'invisible t))
      ("strong_emphasis" (add-face-text-property beg end 'markdown-ts-bold t))
      ("emphasis" (add-face-text-property beg end 'markdown-ts-emphasis t))
      ("strikethrough" (add-face-text-property beg end 'markdown-ts-strikethrough t))
      ("code_span" (add-face-text-property beg end 'markdown-ts-code-span t))
      ("html_tag" (add-face-text-property beg end 'markdown-ts-html-tag t))
      ("entity_reference" (add-face-text-property beg end 'markdown-ts-entity-reference t))
      ("backslash_escape" (put-text-property beg (1+ beg) 'invisible t))
      ((and (or "uri_autolink" "email_autolink") type)
       (add-face-text-property beg end 'markdown-ts-link t)
       (let ((inner (buffer-substring-no-properties (1+ beg) (1- end))))
         (markdown-ts--make-link-button
          beg end (if (equal type "email_autolink") (concat "mailto:" inner) inner)))
       (put-text-property beg (1+ beg) 'invisible t)
       (put-text-property (1- end) end 'invisible t))
      ((or "inline_link" "full_reference_link" "shortcut_link" "image")
       (put-text-property beg end 'invisible t)
       (setq children nil)
       (let ((url (markdown-ts-view-table--link-url node)))
         (dolist (text (treesit-filter-child
                        node (lambda (n) (member (treesit-node-type n)
                                                 '("link_text" "image_description")))))
           (remove-text-properties (treesit-node-start text) (treesit-node-end text)
                                   '(invisible nil))
           (add-face-text-property (treesit-node-start text) (treesit-node-end text)
                                   'markdown-ts-link t)
           ;; 表示文字列上のボタンも、マウスのクリックでは push-button が
           ;; posn-string から辿って action を呼ぶ。
           (markdown-ts--make-link-button (treesit-node-start text) (treesit-node-end text)
                                          url)
           (markdown-ts-view-table--style text)))))
    (when children
      (dolist (child (treesit-node-children node t))
        (markdown-ts-view-table--style child)))))

(defun markdown-ts-view-table--visible-string ()
  "Return the visible text of the current buffer with its faces."
  (let ((pos (point-min)) parts)
    (while (< pos (point-max))
      (let ((next (next-single-property-change pos 'invisible nil (point-max))))
        (unless (get-text-property pos 'invisible)
          (push (buffer-substring pos next) parts))
        (setq pos next)))
    (apply #'concat (nreverse parts))))

(defun markdown-ts-view-table--render-cells (cells)
  "Return CELLS (strings of inline Markdown) rendered as propertized strings."
  (let ((markdown-ts-view-table--source-buffer (current-buffer)))
    (with-current-buffer (markdown-ts-view-table--work-buffer)
      (mapcar (lambda (cell)
                (erase-buffer)
                (insert cell)
                (markdown-ts-view-table--style (treesit-buffer-root-node 'markdown-inline))
                (markdown-ts-view-table--visible-string))
              cells))))

;;;; Table records

;; セルの装飾は開いたときに 1 回だけ描き、ウィンドウ幅が変わったときは
;; 列幅の割り当て・折り返し・行の組み立てだけをやり直すために保持する。
(cl-defstruct (markdown-ts-view-table--tbl
               (:constructor markdown-ts-view-table--tbl-create)
               (:copier nil))
  key aligns natural
  floors      ; 列ごとの縮小の下限
  rows        ; (OVERLAY . CELLS) のリスト。CELLS は区切り行なら :delim
  segments    ; 画面行ごとの display 付き overlay
  full-width) ; 直近の組み立てでの行の桁数

(defun markdown-ts-view-table--delimiter-align (node)
  (let ((l (treesit-search-subtree node "pipe_table_align_left" nil nil 1))
        (r (treesit-search-subtree node "pipe_table_align_right" nil nil 1)))
    (cond ((and l r) 'center) (r 'right) (t 'left))))

(defun markdown-ts-view-table--word-char-p (c)
  (and (= (char-width c) 1) (not (memq c '(?\s ?\t)))))

;; 日本語の文は空白で区切られないため、空白区切りの塊を単語とすると文全体が
;; 1 語になり折り返せなくなる。半角文字が続く範囲だけを単語とみなす。
(defun markdown-ts-view-table--longest-word (s)
  (let ((best 0) (run 0))
    (dotimes (i (length s))
      (if (markdown-ts-view-table--word-char-p (aref s i))
          (setq run (1+ run) best (max best run))
        (setq run 0)))
    best))

(defun markdown-ts-view-table--render-table (table)
  (let* ((rows (treesit-filter-child
                table (lambda (n) (member (treesit-node-type n)
                                          '("pipe_table_header" "pipe_table_delimiter_row"
                                            "pipe_table_row")))))
         (delim (seq-find (lambda (r) (equal (treesit-node-type r) "pipe_table_delimiter_row"))
                          rows))
         (aligns (mapcar #'markdown-ts-view-table--delimiter-align
                         (treesit-filter-child
                          delim (lambda (n) (equal (treesit-node-type n)
                                                   "pipe_table_delimiter_cell")))))
         (ncol (length aligns))
         (data-rows (remq delim rows))
         (raw (mapcar (lambda (r)
                        (let ((cs (mapcar (lambda (c) (string-trim (treesit-node-text c t)))
                                          (treesit-filter-child
                                           r (lambda (n) (equal (treesit-node-type n)
                                                                "pipe_table_cell"))))))
                          (append (take ncol cs)
                                  (make-list (max 0 (- ncol (length cs))) ""))))
                      data-rows))
         (rendered (seq-split (markdown-ts-view-table--render-cells (apply #'append raw))
                              ncol))
         (tbl (markdown-ts-view-table--tbl-create
               :key (treesit-node-start table) :aligns aligns)))
    (when (equal (treesit-node-type (car rows)) "pipe_table_header")
      (dolist (cell (car rendered))
        (add-face-text-property 0 (length cell) 'bold t cell)))
    (setf (markdown-ts-view-table--tbl-rows tbl)
          (mapcar (lambda (row)
                    (let ((ov (save-excursion
                                (goto-char (treesit-node-start row))
                                (make-overlay (line-beginning-position) (line-end-position)))))
                      (overlay-put ov 'markdown-ts-view-table tbl)
                      (overlay-put ov 'evaporate t)
                      (cons ov (if (eq row delim) :delim (pop rendered)))))
                  rows))
    (let* ((columns (apply #'cl-mapcar #'list
                           (seq-remove #'keywordp
                                       (mapcar #'cdr (markdown-ts-view-table--tbl-rows tbl)))))
           (natural (mapcar (lambda (col) (max 1 (apply #'max (mapcar #'string-width col))))
                            columns)))
      (setf (markdown-ts-view-table--tbl-natural tbl) natural
            (markdown-ts-view-table--tbl-floors tbl)
            (cl-mapcar (lambda (w col)
                         (min w (apply #'max markdown-ts-view-table-min-column-width
                                       (mapcar #'markdown-ts-view-table--longest-word col))))
                       natural columns)))
    (push tbl markdown-ts-view-table--tables)))

;;;; Layout

(defun markdown-ts-view-table--fit (natural floors avail)
  "Return column widths between FLOORS and NATURAL fitting AVAIL if possible.
Narrow columns keep their width and the rest is shared by wide ones.
The sum exceeds AVAIL when FLOORS alone do not fit."
  (if (<= (apply #'+ natural) avail)
      natural
    (let* ((n (length natural))
           (res (make-vector n 0))
           (left avail)
           (k n))
      (dolist (i (sort (number-sequence 0 (1- n))
                       :key (lambda (i) (nth i natural))))
        (aset res i (min (nth i natural) (max (nth i floors) (/ left k))))
        (setq left (- left (aref res i))
              k (1- k)))
      (append res nil))))

;; 罫線の位置がずれるため、禁則文字を列幅の外に出す「ぶら下げ」は使えない。
(defun markdown-ts-view-table--kinsoku-break (s i)
  "Return a break index at or before I in S that obeys line-breaking rules.
Move the break back while the next line would start with a character
not allowed at the beginning of a line, or the current line would end
with one not allowed at the end.  Return I if no such index exists."
  (let* ((bad (lambda (j)
                (or (aref (char-category-set (aref s j)) ?>)
                    (aref (char-category-set (aref s (1- j))) ?<))))
         (j i))
    (while (and (> j 1) (funcall bad j))
      (setq j (1- j)))
    (if (funcall bad j) i j)))

(defun markdown-ts-view-table--wrap (s width)
  "Split S into lines of at most WIDTH columns without splitting words.
Breaks fall at spaces inside words and anywhere between wide characters."
  (let (lines)
    (while (> (string-width s) width)
      (let ((cols 0) (i 0))
        (while (<= (+ cols (char-width (aref s i))) width)
          (setq cols (+ cols (char-width (aref s i)))
                i (1+ i)))
        (setq i (max i 1))
        (let ((space (and (< i (length s))
                          (markdown-ts-view-table--word-char-p (aref s (1- i)))
                          (markdown-ts-view-table--word-char-p (aref s i))
                          (cl-position ?\s s :end i :from-end t))))
          (if (and space (> space 0))
              (setq lines (cons (substring s 0 space) lines)
                    s (string-trim-left (substring s (1+ space))))
            (let ((j (markdown-ts-view-table--kinsoku-break s i)))
              (setq lines (cons (string-trim-right (substring s 0 j)) lines)
                    s (string-trim-left (substring s j))))))))
    (nreverse (cons s lines))))

(defun markdown-ts-view-table--align (s width align)
  (let* ((pad (max 0 (- width (string-width s))))
         (left (pcase align ('center (/ pad 2)) ('right pad) (_ 0))))
    (concat (make-string left ?\s) s (make-string (- pad left) ?\s))))

(defun markdown-ts-view-table--rule (widths left mid right)
  (propertize (concat left
                      (mapconcat (lambda (w) (make-string (+ w 2) ?─)) widths mid)
                      right)
              'face 'markdown-ts-delimiter))

(defun markdown-ts-view-table--layout (tbl limit)
  "Lay out TBL to fit LIMIT columns, or at natural width if LIMIT is nil.
Return (TOP BOTTOM . ROWS) where ROWS is a list of (OVERLAY . LINES)."
  (let* ((aligns (markdown-ts-view-table--tbl-aligns tbl))
         (natural (markdown-ts-view-table--tbl-natural tbl))
         (widths (if limit
                     ;; 罫線と前後の空白で 1 列あたり 3 桁、右端で 1 桁使う。
                     (markdown-ts-view-table--fit natural (markdown-ts-view-table--tbl-floors tbl)
                                                  (- limit (1+ (* 3 (length natural)))))
                   natural))
         (bar (propertize "│" 'face 'markdown-ts-delimiter))
         (rows
          (mapcar
           (lambda (entry)
             (let ((cells (cdr entry)))
               (cons (car entry)
                     (if (eq cells :delim)
                         (list (markdown-ts-view-table--rule widths "├" "┼" "┤"))
                       (let* ((pad (make-list markdown-ts-view-table-row-padding nil))
                              (wrapped (cl-mapcar (lambda (cell w)
                                                    (append pad
                                                            (markdown-ts-view-table--wrap cell w)
                                                            pad))
                                                  cells widths))
                              (height (apply #'max (mapcar #'length wrapped))))
                         (cl-loop
                          for k below height
                          collect
                          (concat bar " "
                                  (mapconcat #'identity
                                             (cl-mapcar (lambda (lines w a)
                                                          (markdown-ts-view-table--align
                                                           (or (nth k lines) "") w a))
                                                        wrapped widths aligns)
                                             (concat " " bar " "))
                                  " " bar)))))))
           (markdown-ts-view-table--tbl-rows tbl))))
    (cons (markdown-ts-view-table--rule widths "┌" "┬" "┐")
          (cons (markdown-ts-view-table--rule widths "└" "┴" "┘")
                rows))))

(defun markdown-ts-view-table--width ()
  "Return the column limit for table lines, or nil if no window shows the buffer."
  (when-let* ((wins (get-buffer-window-list nil nil t)))
    ;; 同じバッファを幅の違う複数のウィンドウに表示した場合、overlay は共有されるため
    ;; 最も狭いウィンドウに合わせる。
    (apply #'min (mapcar #'window-max-chars-per-line wins))))

;; 行単位の truncate-lines は Emacs にないため、折り返しを避けるにはセルを折り返し、
;; 列が多すぎて最小幅でも収まらない分は表示文字列を切り詰める。
(defun markdown-ts-view-table--clip (truncate &optional tbl)
  "Fit rendered tables to the window width unless TRUNCATE is non-nil.
TRUNCATE is the effective value of `truncate-lines'.  If TBL is non-nil,
only refit that table."
  (markdown-ts-view-table--with-widths
   (let ((width (and (not truncate) (markdown-ts-view-table--width)))
         (ellipsis (propertize "…" 'face 'markdown-ts-delimiter)))
     (unless tbl
       (setq markdown-ts-view-table--laid-out-width width))
     (dolist (tbl (if tbl (list tbl) markdown-ts-view-table--tables))
       (let* ((layout (markdown-ts-view-table--layout tbl width))
              (rows (cddr layout))
              (off (if width
                       (alist-get (markdown-ts-view-table--tbl-key tbl)
                                  markdown-ts-view-table--offsets 0)
                     0))
              (clip (lambda (s)
                      (cond ((null width) s)
                            ((zerop off) (truncate-string-to-width s width nil nil ellipsis))
                            (t (truncate-string-to-width
                                (concat ellipsis
                                        (truncate-string-to-width
                                         s (string-width s) (1+ off) ?\s))
                                width nil nil ellipsis))))))
         (setf (markdown-ts-view-table--tbl-full-width tbl) (string-width (car layout)))
         (mapc #'delete-overlay (markdown-ts-view-table--tbl-segments tbl))
         (setf (markdown-ts-view-table--tbl-segments tbl)
               (cl-loop with last-ov = (car (car (last rows)))
                        for (ov . lines) in rows
                        for first = t then nil
                        nconc (markdown-ts-view-table--segment
                               ov (mapcar clip
                                          (append (and first (list (car layout)))
                                                  lines
                                                  (and (eq ov last-ov)
                                                       (list (cadr layout)))))))))))))

;; window-start は表示文字列の途中に置けない。表の 1 行を 1 つの display で描くと
;; 何画面行もの表示が 1 つのバッファ位置しか持たず、縦スクロールが表の行単位で
;; 飛ぶ。上スクロールで point の行が最下段に一部だけ残ると、再描画が window-start
;; を戻して先へ進まなくなる。上下の罫線も、before-string・after-string に置くと
;; 固有のバッファ位置を持たないため、行の画面行として扱う。
(defun markdown-ts-view-table--segment (ov lines)
  "Display LINES over the text of row overlay OV, one character per line.
Return the overlays made.  If the row has fewer characters than LINES,
its last character shows the remaining lines."
  (let* ((beg (overlay-start ov))
         (end (overlay-end ov))
         (n (max 1 (min (length lines) (- end beg)))))
    (cl-loop for i below n
             for last = (= i (1- n))
             collect (let ((seg (make-overlay (+ beg i) (if last end (+ beg i 1)))))
                       (overlay-put seg 'evaporate t)
                       (overlay-put seg 'display
                                    (if last
                                        (mapconcat #'identity (nthcdr i lines) "\n")
                                      (concat (nth i lines) "\n")))
                       seg))))

;;;; Horizontal scroll

;; Emacs の hscroll はウィンドウ全体を動かし、truncate-lines が nil では効かないため、
;; 表ごとにずらす桁数を持ち、表示文字列を切り出し直す。
(defun markdown-ts-view-table-hscroll (event)
  "Scroll the table under the mouse horizontally according to EVENT.
Outside a table, fall back to `mwheel-scroll'."
  (interactive "e")
  (let* ((posn (event-start event))
         (win (posn-window posn))
         (pos (posn-point posn))
         (tbl (and (windowp win) pos
                   (with-current-buffer (window-buffer win)
                     (and (not truncate-lines)
                          (seq-some (lambda (ov) (overlay-get ov 'markdown-ts-view-table))
                                    (overlays-at pos)))))))
    (if (not tbl)
        (mwheel-scroll event)
      (with-current-buffer (window-buffer win)
        (let* ((type (event-basic-type event))
               ;; mwheel の既定とは逆に、wheel-right で右側の内容を表示する。
               (sign (* (if (memq type '(wheel-right wheel-down)) 1 -1)
                        (if (and (memq type '(wheel-left wheel-right))
                                 mouse-wheel-flip-direction)
                            -1 1)))
               (key (markdown-ts-view-table--tbl-key tbl))
               (old (alist-get key markdown-ts-view-table--offsets 0))
               (max-offset (max 0 (- (markdown-ts-view-table--tbl-full-width tbl)
                                     (markdown-ts-view-table--width))))
               (new (max 0 (min max-offset
                                (+ old (* sign markdown-ts-view-table-hscroll-step))))))
          (unless (eql new old)
            (setf (alist-get key markdown-ts-view-table--offsets) new)
            (markdown-ts-view-table--clip nil tbl)))))))

(dolist (ev '([wheel-left] [wheel-right] [S-wheel-up] [S-wheel-down]))
  (keymap-set markdown-ts-view-mode-map (key-description ev) #'markdown-ts-view-table-hscroll))

;;;; Setup

(defun markdown-ts-view-table-refresh ()
  "Re-render all pipe tables in the current buffer."
  (interactive)
  (markdown-ts-view-table--clear)
  (markdown-ts-view-table--with-widths
   (dolist (cap (treesit-query-capture 'markdown '((pipe_table) @table)))
     ;; 構文エラーを含む表は行・セルの対応が崩れるため生のまま表示する。
     (unless (treesit-search-subtree (cdr cap) "ERROR" nil t)
       (markdown-ts-view-table--render-table (cdr cap)))))
  (markdown-ts-view-table--clip truncate-lines))

;; 高さだけの変化や、同じバッファを表示する複数ウィンドウからの重複呼び出しでは
;; 幅が変わらないため、組み直さない。
(defun markdown-ts-view-table--on-window-change (win)
  (with-current-buffer (window-buffer win)
    (when (and (derived-mode-p 'markdown-ts-view-mode)
               (not (equal markdown-ts-view-table--laid-out-width
                           (and (not truncate-lines) (markdown-ts-view-table--width)))))
      (markdown-ts-view-table--clip truncate-lines))))

;; watcher は値の変更前に呼ばれるため、新しい値を渡して切り詰め直す。
(defun markdown-ts-view-table--on-truncate-lines (_sym newval op where)
  (when (and (eq op 'set) (buffer-live-p where))
    (with-current-buffer where
      (when (derived-mode-p 'markdown-ts-view-mode)
        (markdown-ts-view-table--clip newval)))))

(add-variable-watcher 'truncate-lines #'markdown-ts-view-table--on-truncate-lines)

(defun markdown-ts-view-table--schedule (&rest _)
  (when (timerp markdown-ts-view-table--timer)
    (cancel-timer markdown-ts-view-table--timer))
  (let ((buf (current-buffer)))
    (setq markdown-ts-view-table--timer
          (run-with-idle-timer 0.2 nil
                               (lambda ()
                                 (when (buffer-live-p buf)
                                   (with-current-buffer buf
                                     (markdown-ts-view-table-refresh))))))))

(defun markdown-ts-view-table--setup ()
  (markdown-ts-view-table-refresh)
  ;; auto-revert 等で内容が変わったときに描き直す。
  (add-hook 'after-change-functions #'markdown-ts-view-table--schedule nil t)
  (add-hook 'window-size-change-functions #'markdown-ts-view-table--on-window-change nil t)
  (add-hook 'window-buffer-change-functions #'markdown-ts-view-table--on-window-change nil t)
  (add-hook 'change-major-mode-hook #'markdown-ts-view-table--clear nil t))

(add-hook 'markdown-ts-view-mode-hook #'markdown-ts-view-table--setup)

(provide 'markdown-ts-view-table)
;;; markdown-ts-view-table.el ends here
