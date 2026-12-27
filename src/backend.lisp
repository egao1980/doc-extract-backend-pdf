(in-package #:doc-extract-backend-pdf)

(defparameter +pdfium-extractor-priority+ 20
  "FIND-EXTRACTOR priority for this pdfium backend. Colocated HTML/office
   backends register at 10. Corporate profile factories should register
   docling/unstructured above 20 so they win for :pdf.")

(defclass pdf-doc-extract-backend (doc-extract-backend)
  ((cffi-library-path :initarg :cffi-library-path
                      :accessor pdf-cffi-library-path
                      :initform nil)
   (driver :initarg :driver :accessor pdf-driver :initform nil)
   (password :initarg :password :accessor pdf-password :initform nil))
  (:documentation
   "doc-extract-protocol PDF backend. DRIVER is a plist of function
designators (:extract-text :extract-metadata :extract-sections
:extract-document :normalize-document). Without a driver and without
libpdfium, GFs signal PDFIUM-NOT-LOADED (a DOC-EXTRACT-UNSUPPORTED)
with USE-VALUE / RETRY."))

(defun make-pdf-doc-extract-backend (&key cffi-library-path driver password)
  "PASSWORD: NIL (default) opens unencrypted PDFs (pdfium gets NULL); a
   string is the user or owner password of an encrypted one."
  (check-type password (or null string))
  (make-instance 'pdf-doc-extract-backend
                 :cffi-library-path cffi-library-path
                 :driver driver
                 :password password))

(defun use-pdf-doc-extract-backend (&rest args &key &allow-other-keys)
  (setf doc-extract-protocol:*doc-extract-backend*
        (apply #'make-pdf-doc-extract-backend args)))

(defun pdf-driver-loaded-p (backend)
  (and (pdf-driver backend) t))

(defun %resolve-fn (designator)
  (cond
    ((null designator) nil)
    ((functionp designator) designator)
    ((and (symbolp designator) (fboundp designator))
     (fdefinition designator))
    ((and (consp designator) (fboundp (car designator)))
     (fdefinition (car designator)))
    (t
     (error 'doc-extract-error
            :format :pdf
            :message (format nil "invalid pdf driver fn ~s" designator)))))

(defun %driver-fn (backend op)
  (let ((driver (pdf-driver backend)))
    (and driver (%resolve-fn (getf driver op)))))

(defun %pdf-string-p (source)
  (and (stringp source)
       (>= (length source) 4)
       (string= source "%PDF" :end1 4)))

(defun %coerce-octets (source)
  (etypecase source
    ((simple-array (unsigned-byte 8) (*)) source)
    ((vector (unsigned-byte 8))
     (make-array (length source)
                 :element-type '(unsigned-byte 8)
                 :initial-contents source))
    (pathname
     (with-open-file (in source :element-type '(unsigned-byte 8)
                                :if-does-not-exist :error)
       (let ((buf (make-array (file-length in)
                              :element-type '(unsigned-byte 8))))
         (read-sequence buf in)
         buf)))
    (string
     (if (%pdf-string-p source)
         (map '(simple-array (unsigned-byte 8) (*)) #'char-code source)
         (%coerce-octets (pathname source))))))

(defun %path-source-p (source)
  (and (not (typep source '(vector (unsigned-byte 8))))
       (not (%pdf-string-p source))
       (or (pathnamep source) (stringp source))))

(defun %text-page-string (text-page)
  (let ((n (%call :text-count-chars text-page)))
    (cond
      ((or (null n) (not (plusp n))) "")
      (t
       (with-foreign-object (buf :uint16 (1+ n))
         (dotimes (i (1+ n))
           (setf (mem-aref buf :uint16 i) 0))
         (%call :text-get-text text-page 0 n buf)
         (or (foreign-string-to-lisp buf :encoding :utf-16le) ""))))))

(defun %page-size (page)
  "(:width W :height H) in points, as the page is shown: the crop box after
/Rotate. NIL when pdfium has no size."
  (let ((width (%call :get-page-width-f page))
        (height (%call :get-page-height-f page)))
    (and (realp width) (plusp width)
         (realp height) (plusp height)
         (list :width width :height height))))

(defun %page-text (doc index &key size)
  "The text of page INDEX; with SIZE, its %PAGE-SIZE as second value."
  (let ((page (%call :load-page doc index)))
    (when (%null-handle-p page)
      (return-from %page-text (values "" nil)))
    (unwind-protect
         (values (let ((tp (%call :text-load-page page)))
                   (if (%null-handle-p tp)
                       ""
                       (unwind-protect
                            (%text-page-string tp)
                         (%call :text-close-page tp))))
                 (and size (%page-size page)))
      (%call :close-page page))))

(defun %document-text (doc)
  (let ((n (or (%call :get-page-count doc) 0)))
    (with-output-to-string (s)
      (dotimes (i n)
        (let ((piece (%page-text doc i)))
          (when (and (plusp i) (plusp (length piece)))
            (terpri s))
          (write-string piece s))))))

(defparameter +meta-tags+
  '(("Title" . :title)
    ("Author" . :author)
    ("Subject" . :subject)
    ("Keywords" . :keywords)
    ("Creator" . :creator)
    ("Producer" . :producer)
    ("CreationDate" . :creation-date)
    ("ModDate" . :mod-date)))

(defun %meta-text (doc tag)
  (let ((nbytes (%call :get-meta-text doc tag (null-pointer) 0)))
    (when (and nbytes (> nbytes 2))
      (with-foreign-object (buf :uint8 nbytes)
        (dotimes (i nbytes)
          (setf (mem-aref buf :uint8 i) 0))
        (%call :get-meta-text doc tag buf nbytes)
        (let ((s (foreign-string-to-lisp buf :encoding :utf-16le)))
          (when (and s (plusp (length s)))
            s))))))

(defun %document-metadata (doc)
  (let ((md (list :format :pdf
                  :page-count (or (%call :get-page-count doc) 0))))
    (dolist (pair +meta-tags+ md)
      (let ((value (%meta-text doc (car pair))))
        (when value
          (setf (getf md (cdr pair)) value))))))

(defun %document-sections (doc)
  (let ((n (or (%call :get-page-count doc) 0))
        (sections '()))
    (dotimes (i n)
      (push (make-extracted-section
             :title (format nil "Page ~D" (1+ i))
             :text (%page-text doc i)
             :level 1)
            sections))
    (nreverse sections)))

(defun %trim-page-text (text)
  (string-trim '(#\Space #\Tab #\Newline #\Return) (or text "")))

(defun %page-section-block (page-index text)
  (let* ((page (1+ page-index))
         (prov (list (make-provenance-entry :page page)))
         (trimmed (%trim-page-text text))
         (kids (when (plusp (length trimmed))
                 (list (make-text-block :text trimmed :provenance prov)))))
    (make-section-block :title (format nil "Page ~D" page)
                        :level 1
                        :provenance prov
                        :children kids)))

(defun %pages-for (count &optional sizes)
  (loop for i from 1 to (or count 0)
        collect (apply #'make-page-info :number i (pop sizes))))

(defun %metadata-from-plist (plist)
  (make-document-metadata
   :title (or (getf plist :title) "")
   :authors (getf plist :authors)
   :dates (getf plist :dates)
   :language (getf plist :language)
   :mimetype (or (getf plist :mimetype)
                 (let ((fmt (getf plist :format)))
                   (when fmt
                     (format nil "~(~a~)" fmt))))
   :filename (getf plist :filename)
   :content-hash (getf plist :content-hash)))

(defun %extracted-from-page-texts (texts metadata-plist &optional sizes)
  "First-class EXTRACTED-DOCUMENT: one section+text-block per page,
   PAGE-INFO list (with SIZES, one %PAGE-SIZE per page), provenance page
   numbers, then ENSURE-IDS."
  (let* ((texts (or texts '()))
         (n (or (getf metadata-plist :page-count) (length texts)))
         (blocks (loop for i from 0 below n
                       for text = (or (nth i texts) "")
                       collect (%page-section-block i text)))
         (md (%metadata-from-plist (or metadata-plist '()))))
    (ensure-ids
     (make-extracted-document :metadata md
                              :blocks blocks
                              :pages (%pages-for n sizes)))))

(defun %native-pages (doc)
  "→ (values texts sizes), one of each per page."
  (let ((n (or (%call :get-page-count doc) 0))
        (texts '())
        (sizes '()))
    (dotimes (i n (values (nreverse texts) (nreverse sizes)))
      (multiple-value-bind (text size) (%page-text doc i :size t)
        (push text texts)
        (push size sizes)))))

(defun %extract-document-native (backend source)
  (multiple-value-bind (texts sizes metadata)
      (%with-document source (pdf-password backend)
                      (lambda (doc)
                        (multiple-value-bind (texts sizes) (%native-pages doc)
                          (values texts sizes (%document-metadata doc)))))
    ;; Pure Lisp: no PDFium state, so outside *PDFIUM-LOCK*.
    (%extracted-from-page-texts texts metadata sizes)))

(defun %native-path (source)
  "The OS path for a pathname or native-path string SOURCE, merged with
*DEFAULT-PATHNAME-DEFAULTS* the way OPEN merges it. NAMESTRING would keep
SBCL's escapes for * ? [ (doc-extract-backend-pdf#14)."
  (uiop:native-namestring
   (merge-pathnames (if (stringp source)
                        (uiop:parse-native-namestring source)
                        source))))

(defun %with-document (source password fn)
  "Open SOURCE, call FN with the document handle and close it on every exit.
Returns FN's values. The whole PDFium session (init, load, FN, close) runs
under *PDFIUM-LOCK*: PDFium is not thread-safe (doc-extract-backend-pdf#17).
Reading a file or coercing a string to octets happens before the lock, so
FN should touch PDFium only and return data for any further pure-Lisp work.
A missing or wrong password signals PDF-PASSWORD-ERROR, outside the lock,
with restart USE-PASSWORD."
  (labels ((run (load)
             ;; (values T results) or (values NIL error-name).
             (with-pdfium-lock ()
               (%ensure-inited)
               (let ((doc (funcall load)))
                 (if (%null-handle-p doc)
                     (values nil (%last-error-name))
                     (unwind-protect
                          (values t (multiple-value-list (funcall fn doc)))
                       (%call :close-document doc))))))
           (attempt (load)
             (loop
               (multiple-value-bind (ok result) (funcall load password)
                 (when ok
                   (return (values-list result)))
                 (if (equal result "password")
                     (restart-case
                         (error 'pdf-password-error
                                :format :pdf
                                :password-supplied-p (and password t)
                                :message "failed to load PDF (password)")
                       (use-password (new)
                         :report "Load the PDF again with another password."
                         :interactive (lambda ()
                                        (format *query-io* "Password: ")
                                        (force-output *query-io*)
                                        (list (read-line *query-io*)))
                         (check-type new (or null string))
                         (setf password new)))
                     (error 'doc-extract-error
                            :format :pdf
                            :message (format nil "failed to load PDF (~a)" result)))))))
    (if (%path-source-p source)
        (let ((path (%native-path source)))
          (attempt (lambda (pw)
                     (run (lambda () (%call :load-document path pw))))))
        (let ((octets (%coerce-octets source)))
          (with-pointer-to-vector-data (ptr octets)
            (attempt (lambda (pw)
                       (run (lambda ()
                              (%call :load-mem-document ptr (length octets) pw))))))))))

(defun %extract-text-native (backend source)
  (%with-document source (pdf-password backend) #'%document-text))

(defun %extract-metadata-native (backend source)
  (%with-document source (pdf-password backend) #'%document-metadata))

(defun %extract-sections-native (backend source)
  (%with-document source (pdf-password backend) #'%document-sections))

(defun %extract (backend source op native-fn &rest keys)
  (tagbody
   :again
     (let ((fn (%driver-fn backend op)))
       (when fn
         (return-from %extract (apply fn backend source keys))))
     (when (pdf-cffi-library-path backend)
       (load-pdfium :library-path (pdf-cffi-library-path backend)))
     (when (or *pdfium-fn-table* *pdfium-loaded*)
       (return-from %extract (funcall native-fn backend source)))
     (restart-case
         (error 'pdfium-not-loaded :format :pdf)
       (use-value (value)
         :report "Use a supplied extracted value"
         :interactive (lambda ()
                        (format *query-io* "Value: ")
                        (force-output *query-io*)
                        (list (read *query-io*)))
         (return-from %extract value))
       (retry ()
         :report "Retry after loading libpdfium or installing a driver"
         (go :again)))))

(defmethod extract-metadata :around ((backend pdf-doc-extract-backend) source
                                     &key format)
  (restart-case (call-next-method)
    (use-value (value)
      :report "Use a supplied metadata plist"
      value)
    (retry ()
      :report "Retry extract-metadata"
      (extract-metadata backend source :format format))))

(defmethod extract-sections :around ((backend pdf-doc-extract-backend) source
                                     &key format)
  (restart-case (call-next-method)
    (use-value (value)
      :report "Use a supplied section list"
      value)
    (retry ()
      :report "Retry extract-sections"
      (extract-sections backend source :format format))))

(defmethod extract-text ((backend pdf-doc-extract-backend) source &key format)
  (%extract backend source :extract-text #'%extract-text-native :format format))

(defmethod extract-metadata ((backend pdf-doc-extract-backend) source &key format)
  (%extract backend source :extract-metadata #'%extract-metadata-native
            :format format))

(defmethod extract-sections ((backend pdf-doc-extract-backend) source &key format)
  (%extract backend source :extract-sections #'%extract-sections-native
            :format format))

(defmethod normalize-document ((backend pdf-doc-extract-backend) raw &key format)
  "Override the protocol sections→document shim: pages, provenance, and
   ids are first-class, not inferred after the fact."
  (let ((fn (%driver-fn backend :normalize-document)))
    (when fn
      (return-from normalize-document (funcall fn backend raw :format format))))
  (let* ((secs (extract-sections backend raw :format format))
         (md (extract-metadata backend raw :format format))
         (texts (mapcar #'section-text secs))
         (plist (if (getf md :page-count)
                    md
                    (list* :page-count (length secs) (copy-list md)))))
    (%extracted-from-page-texts texts plist)))

(defun %extract-document (backend source &key format)
  "Driver first, as for the other GFs: its :EXTRACT-DOCUMENT, else its
   :EXTRACT-SECTIONS through NORMALIZE-DOCUMENT, then libpdfium or the
   mock table, else PDFIUM-NOT-LOADED with USE-VALUE / RETRY."
  (let ((fn (%driver-fn backend :extract-document)))
    (when fn
      (return-from %extract-document (funcall fn backend source :format format))))
  (when (%driver-fn backend :extract-sections)
    (return-from %extract-document
      (normalize-document backend source :format format)))
  (when (pdf-cffi-library-path backend)
    (load-pdfium :library-path (pdf-cffi-library-path backend)))
  (when (or *pdfium-fn-table* *pdfium-loaded*)
    (return-from %extract-document (%extract-document-native backend source)))
  (%extract backend source :extract-document #'%extract-document-native
                           :format format))

(defmethod extract-document ((backend pdf-doc-extract-backend) source &key format)
  (%extract-document backend source :format format))

(register-extractor 'pdf-doc-extract-backend
                    :formats '(:pdf "application/pdf")
                    :priority +pdfium-extractor-priority+)
