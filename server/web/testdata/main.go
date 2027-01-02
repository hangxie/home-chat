// Feed the browser tests real Ogg pages from the server's streaming encoder.
package main

import (
	"context"
	"log"
	"os"

	"github.com/hangxie/home-chat/server/internal/audio"
)

func main() {
	s, err := audio.StartStream(context.Background(), audio.StreamOptions{SampleRate: 24000, Opus: true}, func(page []byte) error {
		_, err := os.Stdout.Write(page)
		return err
	})
	if err != nil {
		log.Fatal(err)
	}
	// Half a second at 24 kHz covers 25 packets plus the encoder delay.
	if err := s.Write(make([]byte, 24000)); err != nil {
		log.Fatal(err)
	}
	if err := s.Close(); err != nil {
		log.Fatal(err)
	}
}
