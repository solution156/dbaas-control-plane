package httpapi

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"strings"

	"github.com/solution156/dbaas-control-plane/internal/core"
)

const (
	cursorVersion = "v1"
	// An unpadded base64url package code, SHA-256 tag and version fit in 160 bytes.
	maxCursorLength = 160
)

var cursorEncoding = base64.RawURLEncoding.Strict()

type cursorKey []byte

type cursorBinding struct {
	Route   string
	Actor   core.Actor
	Project string
	Status  string
	Limit   int
}

func newCursorKey(encoded string) cursorKey {
	if len(encoded) != cursorEncoding.EncodedLen(sha256.Size) {
		return nil
	}
	key, err := cursorEncoding.DecodeString(encoded)
	if err != nil || len(key) != sha256.Size {
		return nil
	}
	return key
}

func (k cursorKey) encode(binding cursorBinding, last string) string {
	return cursorVersion + "." + cursorEncoding.EncodeToString([]byte(last)) + "." +
		cursorEncoding.EncodeToString(k.signature(binding, last))
}

func (k cursorKey) decode(binding cursorBinding, cursor string) (string, bool) {
	if len(cursor) > maxCursorLength || !strings.HasPrefix(cursor, cursorVersion+".") || strings.ContainsAny(cursor, "\r\n") {
		return "", false
	}
	payload, tag, ok := strings.Cut(cursor[len(cursorVersion)+1:], ".")
	if !ok || payload == "" || len(tag) != cursorEncoding.EncodedLen(sha256.Size) {
		return "", false
	}
	last, payloadErr := cursorEncoding.DecodeString(payload)
	signature, tagErr := cursorEncoding.DecodeString(tag)
	if payloadErr != nil || tagErr != nil || !hmac.Equal(signature, k.signature(binding, string(last))) {
		return "", false
	}
	return string(last), true
}

func (k cursorKey) signature(binding cursorBinding, last string) []byte {
	// This struct contains only strings and an integer. JSON keeps every binding
	// field separate, even where issuer, client or subject contain punctuation.
	scope, _ := json.Marshal(binding)
	mac := hmac.New(sha256.New, k)
	mac.Write([]byte(cursorVersion + "\x00"))
	mac.Write(scope)
	mac.Write([]byte{0})
	mac.Write([]byte(last))
	return mac.Sum(nil)
}
