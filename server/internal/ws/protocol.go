package ws

import (
	"encoding/binary"
	"errors"

	"github.com/hangxie/home-chat/server/internal/backend"
	"github.com/hangxie/home-chat/server/internal/turn"
)

const (
	uplinkHeaderBytes   = 4
	downlinkHeaderBytes = 8
	flagChunkEnd        = byte(0x01)
)

// ClientMessage represents any Text JSON control message sent by web or mobile clients.
type ClientMessage struct {
	Type string `json:"type"`

	// Turn fields
	TurnID        uint32            `json:"turn_id,omitempty"`
	Text          string            `json:"text,omitempty"`
	ExpectAudio   bool              `json:"expect_audio,omitempty"`
	AudioFormat   string            `json:"audio_format,omitempty"`
	Codec         string            `json:"codec,omitempty"`
	History       []backend.Message `json:"history,omitempty"`
	Summary       string            `json:"summary,omitempty"`
	SystemPrompt  string            `json:"system_prompt,omitempty"`
	Model         string            `json:"model,omitempty"`
	MaxTokens     int               `json:"max_tokens,omitempty"`
	ContextTokens int               `json:"context_tokens,omitempty"`
	Voice         string            `json:"voice,omitempty"`
	TTS           turn.TTSOverrides `json:"tts,omitempty"`

	// Compaction fields
	ReqID string `json:"req_id,omitempty"`
}

// ParseUplinkBinary parses [4B big-endian turn_id][raw audio bytes].
func ParseUplinkBinary(frame []byte) (uint32, []byte, error) {
	if len(frame) < uplinkHeaderBytes {
		return 0, nil, errors.New("binary audio frame shorter than 4-byte header")
	}
	turnID := binary.BigEndian.Uint32(frame[0:4])
	return turnID, frame[4:], nil
}

// EncodeDownlinkBinary encodes [4B turn_id][2B chunk_index][1B codec][1B flags][audio bytes].
func EncodeDownlinkBinary(f turn.AudioFrame) []byte {
	out := make([]byte, downlinkHeaderBytes+len(f.Data))
	binary.BigEndian.PutUint32(out[0:4], f.TurnID)
	binary.BigEndian.PutUint16(out[4:6], f.ChunkIndex)
	out[6] = f.Codec
	if f.ChunkEnd {
		out[7] = flagChunkEnd
	}
	copy(out[downlinkHeaderBytes:], f.Data)
	return out
}
