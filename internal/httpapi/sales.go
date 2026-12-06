package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/solution156/dbaas-control-plane/internal/core"
)

func publishPackage(db Repository) func(http.ResponseWriter, *http.Request, core.Actor) {
	return func(w http.ResponseWriter, r *http.Request, actor core.Actor) {
		body, ok := readSalesJSON(w, r)
		if !ok {
			return
		}
		req, err := decodePublishPackage(body)
		if err != nil {
			storeError(w, err)
			return
		}
		v, created, err := db.PublishPackage(r.Context(), actor, r.PathValue("code"), req)
		if err == nil && created {
			w.Header().Set("Location", "/v1/admin/package-versions/"+r.PathValue("code"))
		}
		salesReply(w, v, created, err)
	}
}

func retirePackage(db Repository) func(http.ResponseWriter, *http.Request, core.Actor) {
	return func(w http.ResponseWriter, r *http.Request, actor core.Actor) {
		if !emptySalesBody(w, r) {
			return
		}
		v, err := db.RetirePackage(r.Context(), actor, r.PathValue("code"))
		salesReply(w, v, false, err)
	}
}

func registerPackage(db Repository) func(http.ResponseWriter, *http.Request, core.Actor) {
	return func(w http.ResponseWriter, r *http.Request, actor core.Actor) {
		if !emptySalesBody(w, r) {
			return
		}
		v, created, err := db.RegisterPackage(r.Context(), actor, r.PathValue("project"), r.PathValue("code"))
		if err == nil && created {
			w.Header().Set("Location", "/v1/projects/"+r.PathValue("project")+"/package-versions/"+r.PathValue("code")+"/registration")
		}
		salesReply(w, v, created, err)
	}
}

func decideRegistration(db Repository) func(http.ResponseWriter, *http.Request, core.Actor) {
	return func(w http.ResponseWriter, r *http.Request, actor core.Actor) {
		body, ok := readSalesJSON(w, r)
		if !ok {
			return
		}
		var decision string
		if err := decodeSalesObject(body, map[string]any{"decision": &decision}); err != nil {
			storeError(w, err)
			return
		}
		v, err := db.DecideRegistration(r.Context(), actor, r.PathValue("project"), r.PathValue("id"), decision)
		salesReply(w, v, false, err)
	}
}

func readSalesJSON(w http.ResponseWriter, r *http.Request) ([]byte, bool) {
	media, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || media != "application/json" {
		failure(w, 415, "unsupported_media_type")
		return nil, false
	}
	// Allow the longest accepted terms even when every byte is JSON-escaped.
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 32<<10))
	if err != nil {
		storeError(w, core.ErrInvalid)
		return nil, false
	}
	return body, true
}

func emptySalesBody(w http.ResponseWriter, r *http.Request) bool {
	body, err := io.ReadAll(io.LimitReader(r.Body, 1))
	if err != nil || len(body) != 0 {
		storeError(w, core.ErrInvalid)
		return false
	}
	return true
}

func decodePublishPackage(body []byte) (req core.PublishPackageRequest, err error) {
	var profile, price, limit json.RawMessage
	if err := decodeSalesObject(body, map[string]any{
		"profile": &profile, "terms": &req.Terms, "instanceLimit": &limit, "price": &price,
	}); err != nil {
		return req, err
	}
	req.InstanceLimit, err = decodeInstanceLimit(limit)
	if err != nil {
		return req, err
	}
	if err := decodeSalesObject(profile, map[string]any{"code": &req.Profile.Code, "digest": &req.Profile.Digest}); err != nil {
		return req, err
	}
	if price != nil && !bytes.Equal(price, []byte("null")) {
		req.Price = &core.PackagePrice{}
		if err := decodeSalesObject(price, map[string]any{
			"amount": &req.Price.Amount, "currency": &req.Price.Currency, "unit": &req.Price.Unit,
		}); err != nil {
			return req, err
		}
	}
	return req, nil
}

// The JSON decoder has already checked the number's syntax. Normalize it using
// decimal digits so neither rounding nor an exponent-sized allocation is needed.
func decodeInstanceLimit(raw json.RawMessage) (int32, error) {
	if len(raw) == 0 || raw[0] < '0' || raw[0] > '9' {
		return 0, core.ErrInvalid
	}
	mantissa := string(raw)
	var exponent int64
	if i := strings.IndexAny(mantissa, "eE"); i >= 0 {
		var err error
		exponent, err = strconv.ParseInt(mantissa[i+1:], 10, 32)
		if err != nil {
			return 0, core.ErrInvalid
		}
		mantissa = mantissa[:i]
	}
	whole, fraction, _ := strings.Cut(mantissa, ".")
	digits := strings.TrimLeft(whole+fraction, "0")
	significant := strings.TrimRight(digits, "0")
	zeros := exponent + int64(len(digits)-len(significant)-len(fraction))
	if significant == "" || zeros < 0 || int64(len(significant))+zeros > 10 {
		return 0, core.ErrInvalid
	}
	limit, err := strconv.ParseInt(significant+strings.Repeat("0", int(zeros)), 10, 32)
	if err != nil {
		return 0, core.ErrInvalid
	}
	return int32(limit), nil
}

// Decode exact field names and reject duplicate keys, including in nested objects.
func decodeSalesObject(body []byte, fields map[string]any) error {
	if !utf8.Valid(body) || !validJSONSurrogates(body) {
		return core.ErrInvalid
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
		return core.ErrInvalid
	}
	for dec.More() {
		tok, err := dec.Token()
		key, ok := tok.(string)
		dst, known := fields[key]
		if err != nil || !ok || !known || dec.Decode(dst) != nil {
			return core.ErrInvalid
		}
		delete(fields, key)
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim('}') {
		return core.ErrInvalid
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return core.ErrInvalid
	}
	return nil
}

// encoding/json substitutes U+FFFD for unpaired surrogates. Check the original
// escapes before decoding either keys or values. The decoder checks JSON syntax.
func validJSONSurrogates(body []byte) bool {
	for i := 0; i < len(body); i++ {
		if body[i] != '\\' {
			continue
		}
		i++
		if i == len(body) {
			return false
		}
		if body[i] != 'u' {
			continue
		}
		if len(body)-i < 5 {
			return false
		}
		code, err := strconv.ParseUint(string(body[i+1:i+5]), 16, 16)
		if err != nil {
			return false
		}
		i += 4
		switch {
		case code >= 0xd800 && code <= 0xdbff:
			if len(body)-i < 7 || body[i+1] != '\\' || body[i+2] != 'u' {
				return false
			}
			low, err := strconv.ParseUint(string(body[i+3:i+7]), 16, 16)
			if err != nil || low < 0xdc00 || low > 0xdfff {
				return false
			}
			i += 6
		case code >= 0xdc00 && code <= 0xdfff:
			return false
		}
	}
	return true
}

func salesReply(w http.ResponseWriter, result any, created bool, err error) {
	if err != nil {
		storeError(w, err)
		return
	}
	if created {
		reply(w, http.StatusCreated, result)
		return
	}
	reply(w, http.StatusOK, result)
}
