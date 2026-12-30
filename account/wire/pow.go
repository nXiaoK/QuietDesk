package wire

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"time"
)

const (
	MinPOWBits     = 8
	MaxPOWBits     = 26
	DefaultPOWBits = 18
	POWLifetime    = 2 * time.Minute
)

type POWChallenge struct {
	ID        string `json:"id"`
	Salt      string `json:"salt"`
	Bits      int    `json:"bits"`
	ExpiresAt int64  `json:"expiresAt"`
}

type POWSolution struct {
	ID    string `json:"id"`
	Nonce string `json:"nonce"`
}

func (challenge POWChallenge) puzzle() ([24]byte, error) {
	var input [24]byte
	if challenge.ID == "" || challenge.Bits < MinPOWBits || challenge.Bits > MaxPOWBits || challenge.ExpiresAt <= 0 {
		return input, ErrFormat
	}
	salt, err := decodeB64USize(challenge.Salt, 16)
	if err != nil {
		return input, err
	}
	copy(input[:16], salt)
	return input, nil
}

func (challenge POWChallenge) Solve(ctx context.Context) (POWSolution, error) {
	input, err := challenge.puzzle()
	if err != nil {
		return POWSolution{}, err
	}
	for nonce := uint64(0); ; nonce++ {
		if nonce%1024 == 0 {
			if err := ctx.Err(); err != nil {
				return POWSolution{}, err
			}
		}
		binary.BigEndian.PutUint64(input[16:], nonce)
		if meetsPOW(input, challenge.Bits) {
			return POWSolution{ID: challenge.ID, Nonce: EncodeB64U(input[16:])}, nil
		}
	}
}

// Verify checks one proof. The service owns atomic consumption of the challenge.
func (challenge POWChallenge) Verify(solution POWSolution, now time.Time) bool {
	if solution.ID != challenge.ID || now.Unix() >= challenge.ExpiresAt {
		return false
	}
	input, err := challenge.puzzle()
	if err != nil {
		return false
	}
	nonce, err := decodeB64USize(solution.Nonce, 8)
	if err != nil {
		return false
	}
	copy(input[16:], nonce)
	return meetsPOW(input, challenge.Bits)
}

func meetsPOW(input [24]byte, bits int) bool {
	digest := sha256.Sum256(input[:])
	return binary.BigEndian.Uint32(digest[:4])>>(32-bits) == 0
}
