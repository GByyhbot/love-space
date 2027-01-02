package service

import (
	"context"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"io"
	"log"
	"net"
)

// Only callers' constant labels and numeric fields may reach the log.
// A URL error can contain a signed token, a subscription or proxy secrets.
func upstreamFailure(ctx context.Context, route, stage string, code int, err error, attempt int) {
	kind := "other"
	var dns *net.DNSError
	var cert *tls.CertificateVerificationError
	var ne net.Error
	var op *net.OpError
	var domain *DomainError
	switch {
	case code >= 400:
		kind = "http"
	case err == nil:
		kind = "limit"
	case errors.Is(err, context.Canceled):
		kind = "cancelled"
	case errors.As(err, &dns):
		kind = "dns"
	case errors.As(err, &cert):
		kind = "certificate"
	case errors.As(err, &ne) && ne.Timeout():
		kind = "timeout"
	case errors.As(err, &op):
		kind = "network"
	case errors.Is(err, io.ErrUnexpectedEOF):
		kind = "short_read"
	case errors.As(err, &domain):
		kind = "validation"
	}
	id, _ := ctx.Value(mediaTraceKey{}).(string)
	log.Printf("upstream_failure id=%s route=%s stage=%s kind=%s status=%d attempt=%d", id, route, stage, kind, code, attempt)
}

type mediaTraceKey struct{}

// WithMediaTrace accepts only the gateway's 128-bit hexadecimal request ID.
func WithMediaTrace(ctx context.Context, id string) context.Context {
	if len(id) != 32 {
		return ctx
	}
	if _, err := hex.DecodeString(id); err != nil {
		return ctx
	}
	return context.WithValue(ctx, mediaTraceKey{}, id)
}
