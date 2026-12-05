package main

import (
	"database/sql"
	"encoding/json"
	"log"
	"net/http"
	"os"

	_ "github.com/go-sql-driver/mysql"
)

type item struct {
	ID         int    `json:"id"`
	Name       string `json:"name"`
	PriceCents int    `json:"price_cents"`
}

// 数据库在 k3s 节点本机上；Pod 里 10.42.0.1 是节点在 Pod 网络上的地址
func dsn() string {
	if v := os.Getenv("MYAPP_DSN"); v != "" {
		return v
	}
	return "app:app-dev-pw@tcp(10.42.0.1:3306)/appdb"
}

func init() {
	http.HandleFunc("/items", func(w http.ResponseWriter, r *http.Request) {
		db, err := sql.Open("mysql", dsn())
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		defer db.Close()
		rows, err := db.Query("SELECT id, name, price_cents FROM myapp_items WHERE active = 1 ORDER BY id")
		if err != nil {
			log.Printf("items: %v", err)
			http.Error(w, "internal error", http.StatusInternalServerError)
			return
		}
		defer rows.Close()
		items := []item{}
		for rows.Next() {
			var it item
			if err := rows.Scan(&it.ID, &it.Name, &it.PriceCents); err != nil {
				log.Printf("items: %v", err)
				http.Error(w, "internal error", http.StatusInternalServerError)
				return
			}
			items = append(items, it)
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(items)
	})
}
