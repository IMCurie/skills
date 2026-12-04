package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
)

var version = "dev"

func main() {
	log.Printf("myapp starting, version=%s", version)
	if os.Getenv("CRASH") != "" || crash {
		log.Fatal("boom: crash on purpose")
	}
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) { fmt.Fprintf(w, "myapp %s\n", version) })
	log.Fatal(http.ListenAndServe(":8080", nil))
}
