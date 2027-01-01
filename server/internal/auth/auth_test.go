package auth

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/hangxie/home-chat/server/internal/config"
)

func signRS256(t *testing.T, key *rsa.PrivateKey, kid string, claims map[string]any) string {
	t.Helper()
	hdrBytes, _ := json.Marshal(map[string]string{"alg": "RS256", "typ": "JWT", "kid": kid})
	payBytes, _ := json.Marshal(claims)
	input := base64.RawURLEncoding.EncodeToString(hdrBytes) + "." + base64.RawURLEncoding.EncodeToString(payBytes)
	sum := sha256.Sum256([]byte(input))
	sig, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, sum[:])
	if err != nil {
		t.Fatalf("sign: %v", err)
	}
	return input + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func startMockZitadel(t *testing.T) (*httptest.Server, *rsa.PrivateKey) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("rsa key: %v", err)
	}
	var srv *httptest.Server
	mux := http.NewServeMux()
	mux.HandleFunc("GET /.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]string{
			"issuer":                 srv.URL,
			"authorization_endpoint": srv.URL + "/oauth/v2/authorize",
			"token_endpoint":         srv.URL + "/oauth/v2/token",
			"userinfo_endpoint":      srv.URL + "/oidc/v1/userinfo",
			"jwks_uri":               srv.URL + "/oauth/v2/keys",
		})
	})
	mux.HandleFunc("GET /oauth/v2/keys", func(w http.ResponseWriter, _ *http.Request) {
		eBytes := big.NewInt(int64(key.E)).Bytes()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"keys": []map[string]string{{
				"kty": "RSA",
				"kid": "k1",
				"use": "sig",
				"alg": "RS256",
				"n":   base64.RawURLEncoding.EncodeToString(key.N.Bytes()),
				"e":   base64.RawURLEncoding.EncodeToString(eBytes),
			}},
		})
	})
	mux.HandleFunc("POST /oauth/v2/token", func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		idTok := signRS256(t, key, "k1", map[string]any{
			"iss":   srv.URL,
			"sub":   "user-web-1",
			"nonce": r.Form.Get("code"),
			"aud":   "web-client",
			"exp":   time.Now().Add(time.Hour).Unix(),
		})
		_ = json.NewEncoder(w).Encode(map[string]string{
			"access_token": "opaque-web-token",
			"id_token":     idTok,
		})
	})
	mux.HandleFunc("GET /oidc/v1/userinfo", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "Bearer opaque-web-token" {
			_ = json.NewEncoder(w).Encode(User{Sub: "user-web-1", Name: "Alice", Email: "alice@example.com"})
			return
		}
		if r.Header.Get("Authorization") != "Bearer valid-opaque-token" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]string{
			"sub":   "user-opaque-1",
			"name":  "Bob",
			"email": "bob@example.com",
		})
	})
	srv = httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv, key
}

func TestMobileBearerJWTAndOpaqueAnd401(t *testing.T) {
	idp, key := startMockZitadel(t)
	cfg := config.Config{
		OIDCIssuer:         idp.URL,
		OIDCMobileClientID: "mobile-client",
		OIDCAudience:       "api",
		SessionSecret:      "shared-secret-across-replicas",
	}
	mgr, err := NewManager(cfg, idp.Client())
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}

	protected := mgr.RequireAPI(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u, _ := UserFromContext(r.Context())
		_ = json.NewEncoder(w).Encode(u)
	}))

	// 1. Unauthenticated API request returns JSON 401 (never 302).
	rec := httptest.NewRecorder()
	protected.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/voices", nil))
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", rec.Code)
	}

	// 2. Valid Zitadel RS256 JWT succeeds.
	jwt := signRS256(t, key, "k1", map[string]any{
		"iss":   idp.URL,
		"sub":   "user-mob-1",
		"aud":   "api",
		"name":  "Mobile User",
		"email": "mob@example.com",
		"exp":   time.Now().Add(time.Hour).Unix(),
	})
	req := httptest.NewRequest(http.MethodGet, "/api/voices", nil)
	req.Header.Set("Authorization", "Bearer "+jwt)
	rec = httptest.NewRecorder()
	protected.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("valid JWT failed: %d %s", rec.Code, rec.Body.String())
	}

	// 3. Expired JWT fails with 401.
	expiredJWT := signRS256(t, key, "k1", map[string]any{
		"iss": idp.URL,
		"sub": "user-mob-1",
		"aud": "api",
		"exp": time.Now().Add(-time.Hour).Unix(),
	})
	req = httptest.NewRequest(http.MethodGet, "/api/voices", nil)
	req.Header.Set("Authorization", "Bearer "+expiredJWT)
	rec = httptest.NewRecorder()
	protected.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expired JWT should return 401, got %d", rec.Code)
	}

	// 4. Userinfo alone cannot establish the audience.
	req = httptest.NewRequest(http.MethodGet, "/api/voices", nil)
	req.Header.Set("Authorization", "Bearer valid-opaque-token")
	rec = httptest.NewRecorder()
	protected.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("unexpected opaque token status: %d %s", rec.Code, rec.Body.String())
	}
}

func TestWebOIDCCrossReplicaStatelessCookies(t *testing.T) {
	idp, _ := startMockZitadel(t)
	cfg := config.Config{
		OIDCIssuer:      idp.URL,
		OIDCWebClientID: "web-client",
		SessionSecret:   "same-secret-on-both-replicas",
		InsecureCookies: true,
	}
	replicaA, err := NewManager(cfg, idp.Client())
	if err != nil {
		t.Fatalf("replicaA: %v", err)
	}
	replicaB, err := NewManager(cfg, idp.Client())
	if err != nil {
		t.Fatalf("replicaB: %v", err)
	}

	// Start login on Replica A.
	loginRec := httptest.NewRecorder()
	replicaA.HandleLogin(loginRec, httptest.NewRequest(http.MethodGet, "http://home-chat.test/auth/login", nil))
	if loginRec.Code != http.StatusFound {
		t.Fatalf("login status = %d, want 302", loginRec.Code)
	}
	loc, err := url.Parse(loginRec.Header().Get("Location"))
	if err != nil {
		t.Fatalf("parse redirect: %v", err)
	}
	state := loc.Query().Get("state")
	if state == "" || loc.Query().Get("code_challenge") == "" {
		t.Fatalf("missing state or PKCE challenge in redirect %q", loc.String())
	}
	txCookies := loginRec.Result().Cookies()

	// Complete callback on Replica B (different instance, shared SessionSecret).
	cbReq := httptest.NewRequest(http.MethodGet, "http://home-chat.test/auth/callback?code="+url.QueryEscape(loc.Query().Get("nonce"))+"&state="+url.QueryEscape(state), nil)
	for _, c := range txCookies {
		cbReq.AddCookie(c)
	}
	cbRec := httptest.NewRecorder()
	replicaB.HandleCallback(cbRec, cbReq)
	if cbRec.Code != http.StatusFound {
		t.Fatalf("callback on replica B failed: %d %s", cbRec.Code, cbRec.Body.String())
	}

	var sessionCookie *http.Cookie
	for _, c := range cbRec.Result().Cookies() {
		if c.Name == sessionCookieName {
			sessionCookie = c
		}
	}
	if sessionCookie == nil || sessionCookie.Value == "" {
		t.Fatalf("missing encrypted session cookie after callback")
	}

	// Authenticate API request back on Replica A using cookie issued by Replica B.
	apiReq := httptest.NewRequest(http.MethodGet, "http://home-chat.test/api/me", nil)
	apiReq.AddCookie(sessionCookie)
	u, err := replicaA.AuthenticateRequest(apiReq)
	if err != nil {
		t.Fatalf("replicaA failed to authenticate replicaB cookie: %v", err)
	}
	if u.Sub != "user-web-1" || u.Email != "alice@example.com" {
		t.Fatalf("unexpected user: %+v", u)
	}
}

func TestAuthBoundaries(t *testing.T) {
	for _, cfg := range []config.Config{
		{TrustProxyAuth: true}, {OIDCIssuer: "issuer"}, {OIDCIssuer: "issuer", OIDCMobileClientID: "app"}, {OIDCIssuer: "issuer", OIDCWebClientID: "web", OIDCAudience: "web"},
	} {
		if _, err := NewManager(cfg, nil); err == nil {
			t.Fatal("unsafe configuration accepted")
		}
	}
	for _, p := range []string{"//other", "/\\other", "/\t/other", "/\n/other", "https://other"} {
		if localPath(p) != "/" {
			t.Errorf("accepted %q", p)
		}
	}
	if localPath("/chat?a=1") != "/chat?a=1" {
		t.Error("lost local redirect")
	}
	if _, err := parseJWK(jwkKey{Kty: "RSA", Use: "enc", N: "AQAB", E: "AQAB"}); err == nil {
		t.Error("accepted encryption key")
	}
	if err := verifySignature("ES256", &ecdsa.PublicKey{Curve: elliptic.P384()}, nil, nil); err == nil || !strings.Contains(err.Error(), "curve") {
		t.Fatal(err)
	}
}

func TestJWTBindingAndRefresh(t *testing.T) {
	idp, key := startMockZitadel(t)
	m, err := NewManager(config.Config{OIDCIssuer: idp.URL, OIDCWebClientID: "web-client", OIDCAudience: "api"}, idp.Client())
	if err != nil {
		t.Fatal(err)
	}
	claims := map[string]any{"iss": idp.URL, "sub": "user", "exp": time.Now().Add(time.Hour).Unix(), "aud": "web-client", "azp": "web-client"}
	for _, nonce := range []string{"", "other", "expected"} {
		if nonce != "" {
			claims["nonce"] = nonce
		}
		token := signRS256(t, key, "k1", claims)
		if _, err := m.verifyJWT(t.Context(), token, "expected"); (err == nil) != (nonce == "expected") {
			t.Fatalf("nonce %q: %v", nonce, err)
		}
		if _, err := m.VerifyBearerToken(t.Context(), token); err == nil {
			t.Fatal("accepted ID token")
		}
	}
	delete(claims, "nonce")
	for _, aud := range []any{nil, "other", []any{"web-client", "other"}} {
		claims["aud"] = aud
		if err := m.checkAudience(claims, false); err == nil {
			t.Fatalf("accepted %v", aud)
		}
	}
	last := m.lastAttempt
	for _, kid := range []string{"missing", "new"} {
		if _, err := m.getPublicKey(t.Context(), kid); err == nil || m.lastAttempt != last {
			t.Fatal("unexpected refresh")
		}
	}
	m.lastAttempt = time.Now().Add(-time.Minute)
	if _, err := m.getPublicKey(t.Context(), "new"); err == nil || time.Since(m.lastAttempt) > time.Second {
		t.Fatal("expected refresh")
	}
}

func TestRefreshOutlivesCallerAndThrottlesFailure(t *testing.T) {
	idp, _ := startMockZitadel(t)
	m, err := NewManager(config.Config{OIDCIssuer: idp.URL, OIDCAudience: "api"}, idp.Client())
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := m.getPublicKey(ctx, "missing"); err == nil {
		t.Fatal("unknown key accepted")
	}
	if _, err := m.getPublicKey(t.Context(), "k1"); err != nil {
		t.Fatalf("disconnect prevented key loading: %v", err)
	}
	m.jwksAt = time.Now().Add(-time.Hour)
	m.lastAttempt = time.Time{}
	saved := m.discovery.JWKSURI
	m.discovery.JWKSURI = idp.URL + "/unavailable"
	if _, err := m.getPublicKey(t.Context(), "k1"); err == nil {
		t.Fatal("used expired key")
	}
	m.discovery.JWKSURI = saved
	if _, err := m.getPublicKey(t.Context(), "k1"); err == nil {
		t.Fatal("failure bypassed cooldown")
	}
	m.lastAttempt = time.Now().Add(-time.Minute)
	if _, err := m.getPublicKey(t.Context(), "k1"); err != nil {
		t.Fatal(err)
	}
}

func TestUserInfoMustMatchVerifiedSubject(t *testing.T) {
	idp, _ := startMockZitadel(t)
	m, err := NewManager(config.Config{OIDCIssuer: idp.URL, OIDCWebClientID: "web"}, idp.Client())
	if err != nil {
		t.Fatal(err)
	}
	user := User{Sub: "user-web-1", Name: "user-web-1"}
	m.fillProfile(t.Context(), &user, idp.URL+"/oidc/v1/userinfo", "valid-opaque-token")
	if user.Name != user.Sub || user.Email != "" {
		t.Fatal("mixed profiles from different accounts")
	}
}

func TestUserInfoDisplayName(t *testing.T) {
	for _, tc := range []struct{ name, preferred, email, want string }{
		{"Alice", "ali", "alice@example.com", "Alice"},
		{"", "ali", "alice@example.com", "ali"},
		{"", "", "alice@example.com", "alice@example.com"},
		{"", "", "", "123"},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_ = json.NewEncoder(w).Encode(map[string]string{"sub": "123", "name": tc.name, "preferred_username": tc.preferred, "email": tc.email})
		}))
		m := Manager{httpClient: srv.Client()}
		user := User{Sub: "123", Name: "123"}
		m.fillProfile(t.Context(), &user, srv.URL, "test")
		srv.Close()
		if user.Name != tc.want || user.Email != tc.email {
			t.Errorf("got %+v, want %q / %q", user, tc.want, tc.email)
		}
	}
}
