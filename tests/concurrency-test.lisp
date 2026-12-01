;;;; doc-extract-backend-pdf#17: PDFium is not thread-safe, so every PDFium session
;;;; (init, load, read or render, close) runs under one process-wide lock.
;;;;  - mock: a *PDFIUM-FN-TABLE* that records how many sessions overlap; runs in CI.
;;;;  - live: 8 threads x several rounds over the fixtures through libpdfium, each
;;;;    result EQUALP to the single-threaded one; skipped without libpdfium.

(in-package #:doc-extract-backend-pdf/tests)

(defparameter *thread-count* 8)
(defparameter *rounds* 10)

(defun %in-threads (fn &key (threads *thread-count*))
  "Call FN in THREADS threads started together; a list of each thread's result,
or of the condition it signalled."
  (let* ((gate (bt:make-lock "gate"))
         (workers
           (bt:with-lock-held (gate)
             (loop repeat threads
                   collect (bt:make-thread
                            (lambda ()
                              (bt:with-lock-held (gate))
                              (handler-case (funcall fn)
                                (error (e) e)))
                            :name "pdfium-concurrency-test")))))
    (mapcar #'bt:join-thread workers)))

;;; Mock -------------------------------------------------------------------------

(defun %overlap-mock (state)
  "MAKE-MOCK-FFI whose load / close record the open sessions in STATE, a cons
(open . max-open), and yield so that unserialized sessions would overlap."
  (let ((mock (make-mock-ffi))
        (lock (bt:make-lock "overlap")))
    (flet ((enter ()
             (bt:with-lock-held (lock)
               (incf (car state))
               (setf (cdr state) (max (cdr state) (car state))))
             (sleep 0.001)
             (cffi:make-pointer 1)))
      (setf (getf mock :load-mem-document) (lambda (buf size pw)
                                             (declare (ignore buf size pw))
                                             (enter))
            (getf mock :load-document) (lambda (path pw)
                                         (declare (ignore path pw))
                                         (enter))
            (getf mock :close-document) (lambda (doc)
                                          (declare (ignore doc))
                                          (bt:with-lock-held (lock)
                                            (decf (car state))))))
    mock))

(deftest mock-sessions-never-overlap
  (let* ((state (cons 0 0))
         (table (%overlap-mock state))
         (results
           (%in-threads
            (lambda ()
              (let ((doc-extract-backend-pdf:*pdfium-fn-table* table))
                (loop repeat *rounds*
                      collect (doc-extract-protocol:extract-text
                               (%b) *hello-pdf* :format :pdf)))))))
    (ok (every (lambda (r) (and (listp r) (every (lambda (s) (equal s "Hello pdfium")) r)))
               results)
        "every thread extracted the text")
    (ok (= 1 (cdr state)) (format nil "at most one open session (saw ~D)" (cdr state)))
    (ok (zerop (car state)) "every document closed")))

(deftest mock-error-releases-lock-and-closes
  (let* ((closed 0)
         (doc-extract-backend-pdf:*pdfium-fn-table*
           (list* :get-page-count (lambda (doc)
                                    (declare (ignore doc))
                                    (error 'doc-extract-protocol:doc-extract-error
                                           :format :pdf :message "boom"))
                  :close-document (lambda (doc)
                                    (declare (ignore doc))
                                    (incf closed))
                  (make-mock-ffi))))
    (ok (signals (doc-extract-protocol:extract-text (%b) *hello-pdf* :format :pdf)
                 'doc-extract-protocol:doc-extract-error)
        "the condition keeps its type")
    (ok (= 1 closed) "the document was closed")
    (ok (bt:join-thread
         (bt:make-thread
          (lambda ()
            (when (bt:acquire-recursive-lock doc-extract-backend-pdf::*pdfium-lock*)
              (bt:release-recursive-lock doc-extract-backend-pdf::*pdfium-lock*)
              t))))
        "another thread can take the lock afterwards")))

;;; Live -------------------------------------------------------------------------

(defun %concurrency-raster-pdf ()
  (asdf:system-relative-pathname "doc-extract-backend-pdf/tests"
                                 "tests/fixtures/raster.pdf"))

(defun %live-workload ()
  "Every PDFium entry point over the fixtures: text, metadata and sections from
octets and a pathname, the text of the encrypted fixture, and a page render."
  (let ((b (%b))
        (raster (%concurrency-raster-pdf)))
    (list (doc-extract-protocol:extract-text b *hello-pdf* :format :pdf)
          (doc-extract-protocol:extract-metadata b *hello-pdf* :format :pdf)
          (doc-extract-protocol:extract-text b raster :format :pdf)
          (doc-extract-protocol:extract-metadata b raster :format :pdf)
          (mapcar #'doc-extract-protocol:section-text
                  (doc-extract-protocol:extract-sections b raster :format :pdf))
          (doc-extract-protocol:extract-text (%b :password "s3cret") *locked-pdf*
                                             :format :pdf)
          (stack-image:image-pixels
           (doc-extract-backend-pdf:render-page raster 0 :dpi 36)))))

(deftest live-pdfium-concurrent-extract
  (if (doc-extract-backend-pdf:pdfium-available-p)
      (let ((expected (%live-workload)))
        (ok (search "Hello pdfium" (first expected)))
        (dotimes (round 3)
          (let ((results (%in-threads
                          (lambda ()
                            (loop repeat *rounds* collect (%live-workload))))))
            (ok (every (lambda (r)
                         (and (listp r)
                              (every (lambda (one) (equalp one expected)) r)))
                       results)
                (format nil "round ~D: ~D threads x ~D runs equal the single-threaded result"
                        round *thread-count* *rounds*)))))
      (skip "libpdfium not present: ./scripts/stage-pdfium.sh or PDFIUM_NATIVE=<overlay>/native")))
