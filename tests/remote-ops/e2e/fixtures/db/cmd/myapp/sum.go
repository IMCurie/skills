package main

import (
	"errors"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"strings"
)

func init() {
	http.HandleFunc("/sum", sumHandler)
}

func sumHandler(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	rawA, rawB := q.Get("a"), q.Get("b")
	a, errA := parseSumParam(rawA)
	b, errB := parseSumParam(rawB)
	if err := errors.Join(errA, errB); err != nil {
		log.Printf("sum: a=%q b=%q: %v", rawA, rawB, err)
		http.Error(w, "bad request: a and b must be integers", http.StatusBadRequest)
		return
	}
	fmt.Fprintf(w, "%d\n", a+b)
}

// parseSumParam accepts integers with surrounding whitespace. Query decoding
// turns "+" into a space, so "b=+3" arrives as " 3" and must still parse as 3.
func parseSumParam(raw string) (int, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return 0, errors.New("empty value")
	}
	n, err := strconv.Atoi(s)
	if err != nil {
		return 0, fmt.Errorf("parsing %q: %w", s, err)
	}
	return n, nil
}
