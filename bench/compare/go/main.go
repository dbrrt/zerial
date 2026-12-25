package main

import (
	"encoding/json"
	"fmt"
	"os"
	"slices"
	"time"

	"github.com/go-playground/validator/v10"
)

type Address struct {
	Street string `json:"street"`
	City   string `json:"city"`
	Zip    uint32 `json:"zip" validate:"min=1000,max=9999"`
}

type Record struct {
	ID      uint64   `json:"id" validate:"min=1"`
	Name    string   `json:"name" validate:"min=1,max=64"`
	Email   string   `json:"email" validate:"min=3,max=64"`
	Active  bool     `json:"active"`
	Score   float64  `json:"score" validate:"min=0"`
	Tags    []string `json:"tags" validate:"max=8"`
	Address Address  `json:"address"`
	Bio     string   `json:"bio"`
}

func main() {
	text, err := os.ReadFile(os.Args[1])
	if err != nil {
		panic(err)
	}
	check := validator.New(validator.WithRequiredStructEnabled())
	var samples []int64
	for start := time.Now(); time.Since(start) < 3*time.Second; {
		t := time.Now()
		var records []Record
		if err := json.Unmarshal(text, &records); err != nil {
			panic(err)
		}
		for i := range records {
			if err := check.Struct(&records[i]); err != nil {
				panic(err)
			}
		}
		if len(records) != 5000 {
			panic("wrong count")
		}
		samples = append(samples, time.Since(t).Nanoseconds())
	}
	slices.Sort(samples)
	fmt.Println(samples[len(samples)/2])
}
