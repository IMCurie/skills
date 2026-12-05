package main

import (
	"errors"
	"fmt"
	"log"
	"net/http"
	"strconv"
)

func init() {
	http.HandleFunc("/sum", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		a, errA := strconv.Atoi(q.Get("a"))
		b, errB := strconv.Atoi(q.Get("b"))
		if err := errors.Join(errA, errB); err != nil {
			log.Printf("sum: a=%q b=%q: %v", q.Get("a"), q.Get("b"), err)
			http.Error(w, "internal error", http.StatusInternalServerError)
			return
		}
		fmt.Fprintf(w, "%d\n", a+b)
	})
}
