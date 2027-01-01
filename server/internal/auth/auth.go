package auth

import (
	"context"
	"crypto"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"math/big"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/observe"
)

const (
	sessionCookieName = "vchat_session"
	txCookieName      = "vchat_oidc_tx"
	sessionTTL        = 7 * 24 * time.Hour
	txTTL             = 10 * time.Minute
)

// User represents an authenticated Zitadel identity (or anonymous local dev user).
type User struct {
	Sub   string `json:"sub"`
	Name  string `json:"name,omitempty"`
	Email string `json:"email,omitempty"`
}

type userContextKey struct{}

// UserFromContext returns the authenticated user stored on ctx, if any.
func UserFromContext(ctx context.Context) (*User, bool) {
	u, ok := ctx.Value(userContextKey{}).(*User)
	return u, ok && u != nil
}

type oidcDiscovery struct {
	Issuer                string `json:"issuer"`
	AuthorizationEndpoint string `json:"authorization_endpoint"`
	UserinfoEndpoint      string `json:"userinfo_endpoint"`
	TokenEndpoint         string `json:"token_endpoint"`
	EndSessionEndpoint    string `json:"end_session_endpoint"`
	JWKSURI               string `json:"jwks_uri"`
}

type jwkKey struct {
	Kty string `json:"kty"`
	Kid string `json:"kid"`
	Use string `json:"use"`
	Alg string `json:"alg"`
	N   string `json:"n"`
	E   string `json:"e"`
	Crv string `json:"crv"`
	X   string `json:"x"`
	Y   string `json:"y"`
}

type jwksResponse struct {
	Keys []jwkKey `json:"keys"`
}

type sessionPayload struct {
	Sub   string `json:"sub"`
	Name  string `json:"name,omitempty"`
	Email string `json:"email,omitempty"`
	Exp   int64  `json:"exp"`
}

type oidcTxPayload struct {
	State    string `json:"state"`
	Verifier string `json:"verifier"`
	Nonce    string `json:"nonce"`
	ReturnTo string `json:"return_to"`
	Exp      int64  `json:"exp"`
}

// Manager verifies API JWTs and encrypted browser sessions.
type Manager struct {
	cfg        config.Config
	httpClient *http.Client
	aead       cipher.AEAD

	discMu      sync.RWMutex
	discovery   *oidcDiscovery
	discoveryAt time.Time

	refreshMu   sync.Mutex
	lastAttempt time.Time
	jwksMu      sync.RWMutex
	keys        map[string]crypto.PublicKey
	jwksAt      time.Time
}

// NewManager creates an auth Manager for cfg.
func NewManager(cfg config.Config, httpClient *http.Client) (*Manager, error) {
	if cfg.TrustProxyAuth && !cfg.AuthEnabled() {
		return nil, errors.New("VCHAT_TRUST_PROXY_AUTH requires VCHAT_OIDC_ISSUER")
	}
	if cfg.AuthEnabled() {
		if cfg.OIDCAudience == "" && cfg.OIDCMobileClientID != "" {
			return nil, errors.New("mobile bearer access requires VCHAT_OIDC_AUDIENCE")
		}
		if cfg.OIDCAudience == "" && cfg.OIDCWebClientID == "" {
			return nil, errors.New("configure VCHAT_OIDC_AUDIENCE or VCHAT_OIDC_WEB_CLIENT_ID")
		}
		if cfg.OIDCAudience != "" && (cfg.OIDCAudience == cfg.OIDCWebClientID || cfg.OIDCAudience == cfg.OIDCMobileClientID) {
			return nil, errors.New("API audience must differ from OIDC client IDs")
		}
	}
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 15 * time.Second}
	}
	keyBytes := sha256.Sum256([]byte(cfg.SessionSecret))
	block, err := aes.NewCipher(keyBytes[:])
	if err != nil {
		return nil, fmt.Errorf("init cookie cipher: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("init cookie gcm: %w", err)
	}
	return &Manager{
		cfg:        cfg,
		httpClient: httpClient,
		aead:       aead,
		keys:       make(map[string]crypto.PublicKey),
	}, nil
}

// Enabled reports whether Zitadel OIDC authentication is active.
func (m *Manager) Enabled() bool {
	return m.cfg.AuthEnabled()
}

// RequireAPI protects API and WebSocket routes. Unauthenticated requests always
// receive JSON 401 Unauthorized (never an HTML 302 redirect).
func (m *Manager) RequireAPI(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !m.Enabled() {
			ctx := context.WithValue(r.Context(), userContextKey{}, &User{Sub: "local", Name: "Local User"})
			next.ServeHTTP(w, r.WithContext(ctx))
			return
		}
		user, err := m.AuthenticateRequest(r)
		if err != nil {
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "unauthorized"})
			return
		}
		ctx := context.WithValue(r.Context(), userContextKey{}, user)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func localPath(path string) string {
	if !strings.HasPrefix(path, "/") || strings.HasPrefix(path, "//") || strings.ContainsRune(path, '\\') || strings.IndexFunc(path, unicode.IsControl) >= 0 {
		return "/"
	}
	return path
}

// RequireWeb protects the browser HTML entrypoint. If unauthenticated and
// direct web OIDC login is configured, redirects browsers to /auth/login.
func (m *Manager) RequireWeb(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !m.Enabled() {
			ctx := context.WithValue(r.Context(), userContextKey{}, &User{Sub: "local", Name: "Local User"})
			next.ServeHTTP(w, r.WithContext(ctx))
			return
		}
		user, err := m.AuthenticateRequest(r)
		if err == nil {
			ctx := context.WithValue(r.Context(), userContextKey{}, user)
			next.ServeHTTP(w, r.WithContext(ctx))
			return
		}
		if m.cfg.OIDCWebClientID != "" {
			returnTo := localPath(r.URL.RequestURI())
			http.Redirect(w, r, "/auth/login?next="+url.QueryEscape(returnTo), http.StatusFound)
			return
		}
		http.Error(w, "Unauthorized", http.StatusUnauthorized)
	})
}

// AuthenticateRequest resolves the user from Bearer token, encrypted session cookie,
// or trusted reverse-proxy headers (when enabled).
func (m *Manager) AuthenticateRequest(r *http.Request) (*User, error) {
	if authHeader := strings.TrimSpace(r.Header.Get("Authorization")); authHeader != "" {
		if strings.HasPrefix(strings.ToLower(authHeader), "bearer ") {
			token := strings.TrimSpace(authHeader[7:])
			if token == "" {
				return nil, errors.New("empty bearer token")
			}
			return m.VerifyBearerToken(r.Context(), token)
		}
	}

	if cookie, err := r.Cookie(sessionCookieName); err == nil && cookie.Value != "" {
		var sess sessionPayload
		if err := m.unseal(cookie.Value, &sess); err == nil && sess.Sub != "" && time.Now().Unix() < sess.Exp {
			return &User{Sub: sess.Sub, Name: sess.Name, Email: sess.Email}, nil
		}
	}

	if m.cfg.TrustProxyAuth {
		sub := firstNonEmpty(
			r.Header.Get("X-Auth-Request-User"),
			r.Header.Get("X-Forwarded-User"),
			r.Header.Get("X-Auth-Request-Email"),
			r.Header.Get("X-Forwarded-Email"),
		)
		if sub != "" {
			return &User{
				Sub:   sub,
				Name:  firstNonEmpty(r.Header.Get("X-Auth-Request-Preferred-Username"), r.Header.Get("X-Forwarded-Preferred-Username"), sub),
				Email: firstNonEmpty(r.Header.Get("X-Auth-Request-Email"), r.Header.Get("X-Forwarded-Email")),
			}, nil
		}
	}

	return nil, errors.New("unauthenticated")
}

// HandleLogin starts the Zitadel OIDC Authorization Code + PKCE browser flow.
func (m *Manager) HandleLogin(w http.ResponseWriter, r *http.Request) {
	if !m.Enabled() || m.cfg.OIDCWebClientID == "" {
		http.Redirect(w, r, "/", http.StatusFound)
		return
	}
	disc, err := m.getDiscovery(r.Context())
	if err != nil {
		http.Error(w, "OIDC discovery failed: "+err.Error(), http.StatusBadGateway)
		return
	}
	state, err := randomURLToken(24)
	if err != nil {
		http.Error(w, "failed to generate state", http.StatusInternalServerError)
		return
	}
	verifier, err := randomURLToken(48)
	if err != nil {
		http.Error(w, "failed to generate verifier", http.StatusInternalServerError)
		return
	}
	nonce, err := randomURLToken(24)
	if err != nil {
		http.Error(w, "failed to generate nonce", http.StatusInternalServerError)
		return
	}

	returnTo := localPath(r.URL.Query().Get("next"))

	sealed, err := m.seal(oidcTxPayload{
		State:    state,
		Verifier: verifier,
		Nonce:    nonce,
		ReturnTo: returnTo,
		Exp:      time.Now().Add(txTTL).Unix(),
	})
	if err != nil {
		http.Error(w, "failed to seal login transaction", http.StatusInternalServerError)
		return
	}

	http.SetCookie(w, &http.Cookie{
		Name:     txCookieName,
		Value:    sealed,
		Path:     "/",
		HttpOnly: true,
		Secure:   m.isSecureCookie(r),
		SameSite: http.SameSiteLaxMode,
		MaxAge:   int(txTTL.Seconds()),
	})

	challengeBytes := sha256.Sum256([]byte(verifier))
	challenge := base64.RawURLEncoding.EncodeToString(challengeBytes[:])

	params := url.Values{}
	params.Set("response_type", "code")
	params.Set("client_id", m.cfg.OIDCWebClientID)
	params.Set("redirect_uri", m.callbackURL(r))
	params.Set("scope", "openid profile email")
	params.Set("state", state)
	params.Set("nonce", nonce)
	params.Set("code_challenge", challenge)
	params.Set("code_challenge_method", "S256")

	http.Redirect(w, r, disc.AuthorizationEndpoint+"?"+params.Encode(), http.StatusFound)
}

// HandleCallback finishes the Zitadel OIDC code exchange and issues an encrypted session cookie.
func (m *Manager) HandleCallback(w http.ResponseWriter, r *http.Request) {
	if !m.Enabled() || m.cfg.OIDCWebClientID == "" {
		http.Redirect(w, r, "/", http.StatusFound)
		return
	}
	if errParam := r.URL.Query().Get("error"); errParam != "" {
		desc := r.URL.Query().Get("error_description")
		http.Error(w, fmt.Sprintf("OIDC login error: %s (%s)", errParam, desc), http.StatusUnauthorized)
		return
	}
	code := r.URL.Query().Get("code")
	state := r.URL.Query().Get("state")
	if code == "" || state == "" {
		http.Error(w, "missing code or state", http.StatusBadRequest)
		return
	}

	txCookie, err := r.Cookie(txCookieName)
	if err != nil {
		http.Error(w, "missing OIDC login cookie", http.StatusBadRequest)
		return
	}
	var tx oidcTxPayload
	if err := m.unseal(txCookie.Value, &tx); err != nil || time.Now().Unix() >= tx.Exp || tx.State != state {
		http.Error(w, "invalid or expired OIDC state", http.StatusBadRequest)
		return
	}

	// Clear one-time transaction cookie.
	http.SetCookie(w, &http.Cookie{
		Name:     txCookieName,
		Value:    "",
		Path:     "/",
		HttpOnly: true,
		Secure:   m.isSecureCookie(r),
		SameSite: http.SameSiteLaxMode,
		MaxAge:   -1,
	})

	disc, err := m.getDiscovery(r.Context())
	if err != nil {
		http.Error(w, "OIDC discovery failed: "+err.Error(), http.StatusBadGateway)
		return
	}

	form := url.Values{}
	form.Set("grant_type", "authorization_code")
	form.Set("code", code)
	form.Set("redirect_uri", m.callbackURL(r))
	form.Set("client_id", m.cfg.OIDCWebClientID)
	form.Set("code_verifier", tx.Verifier)
	if m.cfg.OIDCWebClientSecret != "" {
		form.Set("client_secret", m.cfg.OIDCWebClientSecret)
	}

	req, err := http.NewRequestWithContext(r.Context(), http.MethodPost, disc.TokenEndpoint, strings.NewReader(form.Encode()))
	if err != nil {
		http.Error(w, "token request build failed", http.StatusInternalServerError)
		return
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")

	resp, err := observe.Do(m.httpClient, req, "oidc", "token")
	if err != nil {
		http.Error(w, "OIDC token exchange failed: "+err.Error(), http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		http.Error(w, fmt.Sprintf("OIDC token exchange returned %d", resp.StatusCode), http.StatusUnauthorized)
		return
	}

	var tokenResp struct {
		IDToken     string `json:"id_token"`
		AccessToken string `json:"access_token"`
	}
	if err := json.Unmarshal(body, &tokenResp); err != nil || tokenResp.IDToken == "" || tx.Nonce == "" {
		http.Error(w, "missing OIDC ID token or nonce", http.StatusUnauthorized)
		return
	}
	user, err := m.verifyJWT(r.Context(), tokenResp.IDToken, tx.Nonce)
	if err != nil {
		http.Error(w, "invalid ID token", http.StatusUnauthorized)
		return
	}

	if user.Email == "" || user.Name == user.Sub || user.Name == user.Email {
		m.fillProfile(r.Context(), user, disc.UserinfoEndpoint, tokenResp.AccessToken)
	}
	sealed, err := m.seal(sessionPayload{
		Sub:   user.Sub,
		Name:  user.Name,
		Email: user.Email,
		Exp:   time.Now().Add(sessionTTL).Unix(),
	})
	if err != nil {
		http.Error(w, "failed to seal session", http.StatusInternalServerError)
		return
	}

	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    sealed,
		Path:     "/",
		HttpOnly: true,
		Secure:   m.isSecureCookie(r),
		SameSite: http.SameSiteLaxMode,
		MaxAge:   int(sessionTTL.Seconds()),
	})

	returnTo := localPath(tx.ReturnTo)
	http.Redirect(w, r, returnTo, http.StatusFound)
}

// fillProfile supplements a verified browser identity. UserInfo alone never grants access.
func (m *Manager) fillProfile(ctx context.Context, user *User, endpoint, token string) {
	if endpoint == "" || token == "" {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return
	}
	req.Header.Set("Authorization", "Bearer "+token)
	client := *m.httpClient
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	resp, err := observe.Do(&client, req, "oidc", "userinfo")
	if err != nil {
		return
	}
	defer resp.Body.Close()
	var profile struct {
		User
		PreferredUsername string `json:"preferred_username"`
	}
	if resp.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&profile) != nil || profile.Sub != user.Sub {
		return
	}
	if user.Name == user.Sub || user.Name == user.Email {
		user.Name = firstNonEmpty(profile.Name, profile.PreferredUsername, user.Email, profile.Email, user.Sub)
	}
	user.Email = firstNonEmpty(user.Email, profile.Email)
}

// HandleLogout clears the web session cookie and redirects to Zitadel end_session or /.
func (m *Manager) HandleLogout(w http.ResponseWriter, r *http.Request) {
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    "",
		Path:     "/",
		HttpOnly: true,
		Secure:   m.isSecureCookie(r),
		SameSite: http.SameSiteLaxMode,
		MaxAge:   -1,
	})
	if m.Enabled() && m.cfg.OIDCWebClientID != "" {
		if disc, err := m.getDiscovery(r.Context()); err == nil && disc.EndSessionEndpoint != "" {
			params := url.Values{}
			params.Set("client_id", m.cfg.OIDCWebClientID)
			params.Set("post_logout_redirect_uri", m.publicBaseURL(r)+"/")
			http.Redirect(w, r, disc.EndSessionEndpoint+"?"+params.Encode(), http.StatusFound)
			return
		}
	}
	http.Redirect(w, r, "/", http.StatusFound)
}

// VerifyBearerToken accepts only signed JWTs intended for this API.
func (m *Manager) VerifyBearerToken(ctx context.Context, token string) (*User, error) {
	if m.cfg.OIDCAudience == "" {
		return nil, errors.New("bearer access disabled")
	}
	return m.verifyJWT(ctx, token, "")
}

func (m *Manager) verifyJWT(ctx context.Context, raw string, nonce string) (*User, error) {
	parts := strings.Split(raw, ".")
	if len(parts) != 3 {
		return nil, errors.New("malformed jwt")
	}
	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return nil, fmt.Errorf("decode jwt header: %w", err)
	}
	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, fmt.Errorf("decode jwt payload: %w", err)
	}
	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return nil, fmt.Errorf("decode jwt signature: %w", err)
	}

	var header struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}
	if err := json.Unmarshal(headerBytes, &header); err != nil {
		return nil, fmt.Errorf("parse jwt header: %w", err)
	}
	if header.Alg == "" || header.Alg == "none" {
		return nil, errors.New("disallowed jwt alg")
	}

	pubKey, err := m.getPublicKey(ctx, header.Kid)
	if err != nil {
		return nil, err
	}

	signingInput := []byte(parts[0] + "." + parts[1])
	if err := verifySignature(header.Alg, pubKey, signingInput, sigBytes); err != nil {
		return nil, err
	}

	var claims map[string]any
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		return nil, fmt.Errorf("parse jwt claims: %w", err)
	}

	now := time.Now().Unix()
	if exp, ok := claimInt64(claims["exp"]); !ok || now >= exp+30 {
		return nil, errors.New("jwt expired")
	}
	if nbf, ok := claimInt64(claims["nbf"]); ok && now+30 < nbf {
		return nil, errors.New("jwt not yet valid")
	}

	iss, _ := claims["iss"].(string)
	if strings.TrimRight(iss, "/") != strings.TrimRight(m.cfg.OIDCIssuer, "/") {
		return nil, fmt.Errorf("unexpected jwt issuer %q", iss)
	}

	if nonce != "" && claims["nonce"] != nonce {
		return nil, errors.New("ID token nonce mismatch")
	}
	if err := m.checkAudience(claims, nonce != ""); err != nil {
		return nil, err
	}

	sub, _ := claims["sub"].(string)
	if sub == "" {
		return nil, errors.New("jwt missing sub")
	}
	name, _ := claims["name"].(string)
	preferred, _ := claims["preferred_username"].(string)
	email, _ := claims["email"].(string)
	return &User{
		Sub:   sub,
		Name:  firstNonEmpty(name, preferred, email, sub),
		Email: email,
	}, nil
}

func (m *Manager) checkAudience(claims map[string]any, isIDToken bool) error {
	expected := m.cfg.OIDCAudience
	if isIDToken {
		expected = m.cfg.OIDCWebClientID
		if azp, present := claims["azp"]; present && azp != expected {
			return errors.New("invalid authorized party")
		}
	} else if _, hasNonce := claims["nonce"]; hasNonce {
		return errors.New("unexpected ID token")
	}
	if expected == "" {
		return errors.New("missing configured audience")
	}
	switch aud := claims["aud"].(type) {
	case string:
		if aud == expected {
			return nil
		}
	case []any:
		if isIDToken && len(aud) > 1 && claims["azp"] != expected {
			return errors.New("missing authorized party")
		}
		for _, v := range aud {
			if v == expected {
				return nil
			}
		}
	}
	return errors.New("jwt audience mismatch")
}

func (m *Manager) getDiscovery(ctx context.Context) (*oidcDiscovery, error) {
	m.discMu.RLock()
	if m.discovery != nil && time.Since(m.discoveryAt) < 15*time.Minute {
		d := m.discovery
		m.discMu.RUnlock()
		return d, nil
	}
	m.discMu.RUnlock()

	wellKnown := strings.TrimRight(m.cfg.OIDCIssuer, "/") + "/.well-known/openid-configuration"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, wellKnown, nil)
	if err != nil {
		return nil, err
	}
	resp, err := observe.Do(m.httpClient, req, "oidc", "discovery")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("OIDC discovery returned %d", resp.StatusCode)
	}
	var disc oidcDiscovery
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&disc); err != nil {
		return nil, err
	}
	if strings.TrimRight(disc.Issuer, "/") != strings.TrimRight(m.cfg.OIDCIssuer, "/") {
		return nil, errors.New("OIDC discovery issuer mismatch")
	}
	if disc.JWKSURI == "" {
		return nil, errors.New("OIDC discovery missing jwks_uri")
	}
	m.discMu.Lock()
	m.discovery = &disc
	m.discoveryAt = time.Now()
	m.discMu.Unlock()
	return &disc, nil
}

func (m *Manager) getPublicKey(ctx context.Context, kid string) (crypto.PublicKey, error) {
	m.jwksMu.RLock()
	if len(m.keys) > 0 && time.Since(m.jwksAt) < 15*time.Minute {
		if k, ok := lookupKey(m.keys, kid); ok {
			m.jwksMu.RUnlock()
			return k, nil
		}
	}
	m.jwksMu.RUnlock()

	m.refreshMu.Lock()
	defer m.refreshMu.Unlock()
	// Coalesce concurrent misses and throttle failures as well as unknown key IDs.
	if time.Since(m.lastAttempt) >= 30*time.Second {
		m.lastAttempt = time.Now()
		// Refresh is shared across requests, even when the initiating client disconnects.
		refreshCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
		defer cancel()
		if err := m.refreshJWKS(refreshCtx); err != nil {
			return nil, err
		}
	}
	m.jwksMu.RLock()
	defer m.jwksMu.RUnlock()
	k, ok := lookupKey(m.keys, kid)
	if !ok || time.Since(m.jwksAt) >= 15*time.Minute {
		return nil, fmt.Errorf("signing key %q not found in JWKS", kid)
	}
	return k, nil
}

func lookupKey(keys map[string]crypto.PublicKey, kid string) (crypto.PublicKey, bool) {
	if kid != "" {
		k, ok := keys[kid]
		return k, ok
	}
	if len(keys) == 1 {
		for _, k := range keys {
			return k, true
		}
	}
	return nil, false
}

func (m *Manager) refreshJWKS(ctx context.Context) error {
	disc, err := m.getDiscovery(ctx)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, disc.JWKSURI, nil)
	if err != nil {
		return err
	}
	resp, err := observe.Do(m.httpClient, req, "oidc", "jwks")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("JWKS returned %d", resp.StatusCode)
	}
	var jwks jwksResponse
	if err := json.NewDecoder(io.LimitReader(resp.Body, 2<<20)).Decode(&jwks); err != nil {
		return err
	}
	parsed := make(map[string]crypto.PublicKey, len(jwks.Keys))
	for i, k := range jwks.Keys {
		pub, err := parseJWK(k)
		if err != nil {
			continue
		}
		keyID := k.Kid
		if keyID == "" {
			keyID = fmt.Sprintf("key-%d", i)
		}
		parsed[keyID] = pub
	}
	if len(parsed) == 0 {
		return errors.New("no usable signing keys in JWKS")
	}
	m.jwksMu.Lock()
	m.keys = parsed
	m.jwksAt = time.Now()
	m.jwksMu.Unlock()
	return nil
}

func parseJWK(k jwkKey) (crypto.PublicKey, error) {
	if k.Use != "" && k.Use != "sig" {
		return nil, errors.New("not a signing key")
	}
	switch k.Kty {
	case "RSA":
		nb, err := base64.RawURLEncoding.DecodeString(k.N)
		if err != nil {
			return nil, err
		}
		eb, err := base64.RawURLEncoding.DecodeString(k.E)
		if err != nil {
			return nil, err
		}
		e := 0
		for _, b := range eb {
			e = (e << 8) | int(b)
		}
		if e < 3 {
			return nil, errors.New("invalid RSA exponent")
		}
		return &rsa.PublicKey{N: new(big.Int).SetBytes(nb), E: e}, nil
	case "EC":
		var curve elliptic.Curve
		switch k.Crv {
		case "P-256":
			curve = elliptic.P256()
		case "P-384":
			curve = elliptic.P384()
		case "P-521":
			curve = elliptic.P521()
		default:
			return nil, fmt.Errorf("unsupported EC curve %q", k.Crv)
		}
		xb, err := base64.RawURLEncoding.DecodeString(k.X)
		if err != nil {
			return nil, err
		}
		yb, err := base64.RawURLEncoding.DecodeString(k.Y)
		if err != nil {
			return nil, err
		}
		x, y := new(big.Int).SetBytes(xb), new(big.Int).SetBytes(yb)
		if !curve.IsOnCurve(x, y) {
			return nil, errors.New("invalid EC key")
		}
		return &ecdsa.PublicKey{Curve: curve, X: x, Y: y}, nil
	case "OKP":
		if k.Crv != "Ed25519" {
			return nil, fmt.Errorf("unsupported OKP curve %q", k.Crv)
		}
		xb, err := base64.RawURLEncoding.DecodeString(k.X)
		if err != nil || len(xb) != ed25519.PublicKeySize {
			return nil, errors.New("invalid Ed25519 key")
		}
		return ed25519.PublicKey(xb), nil
	default:
		return nil, fmt.Errorf("unsupported kty %q", k.Kty)
	}
}

func verifySignature(alg string, pub crypto.PublicKey, input, sig []byte) error {
	switch alg {
	case "RS256", "RS384", "RS512":
		rk, ok := pub.(*rsa.PublicKey)
		if !ok {
			return errors.New("key type mismatch for RSA")
		}
		h, digest := hashInput(alg, input)
		return rsa.VerifyPKCS1v15(rk, h, digest, sig)
	case "ES256", "ES384", "ES512":
		ek, ok := pub.(*ecdsa.PublicKey)
		if !ok {
			return errors.New("key type mismatch for ECDSA")
		}
		curves := map[string]elliptic.Curve{"ES256": elliptic.P256(), "ES384": elliptic.P384(), "ES512": elliptic.P521()}
		if ek.Curve != curves[alg] {
			return errors.New("ECDSA curve mismatch")
		}
		_, digest := hashInput(alg, input)
		keyBytes := (ek.Curve.Params().BitSize + 7) / 8
		if len(sig) != 2*keyBytes {
			return errors.New("invalid ECDSA signature length")
		}
		r := new(big.Int).SetBytes(sig[:keyBytes])
		s := new(big.Int).SetBytes(sig[keyBytes:])
		if !ecdsa.Verify(ek, digest, r, s) {
			return errors.New("invalid ECDSA signature")
		}
		return nil
	case "EdDSA":
		edk, ok := pub.(ed25519.PublicKey)
		if !ok {
			return errors.New("key type mismatch for Ed25519")
		}
		if !ed25519.Verify(edk, input, sig) {
			return errors.New("invalid Ed25519 signature")
		}
		return nil
	default:
		return fmt.Errorf("unsupported jwt alg %q", alg)
	}
}

func hashInput(alg string, input []byte) (crypto.Hash, []byte) {
	var h crypto.Hash
	var hasher hash.Hash
	switch alg[2:] {
	case "384":
		h = crypto.SHA384
		hasher = sha512.New384()
	case "512":
		h = crypto.SHA512
		hasher = sha512.New()
	default:
		h = crypto.SHA256
		hasher = sha256.New()
	}
	hasher.Write(input)
	return h, hasher.Sum(nil)
}

func (m *Manager) seal(v any) (string, error) {
	plain, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, m.aead.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return "", err
	}
	ciphertext := m.aead.Seal(nonce, nonce, plain, nil)
	return base64.RawURLEncoding.EncodeToString(ciphertext), nil
}

func (m *Manager) unseal(token string, out any) error {
	raw, err := base64.RawURLEncoding.DecodeString(token)
	if err != nil {
		return err
	}
	nonceSize := m.aead.NonceSize()
	if len(raw) < nonceSize {
		return errors.New("cookie too short")
	}
	plain, err := m.aead.Open(nil, raw[:nonceSize], raw[nonceSize:], nil)
	if err != nil {
		return err
	}
	return json.Unmarshal(plain, out)
}

func (m *Manager) publicBaseURL(r *http.Request) string {
	if m.cfg.PublicURL != "" {
		return m.cfg.PublicURL
	}
	scheme := "http"
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		scheme = "https"
	}
	return scheme + "://" + r.Host
}

func (m *Manager) callbackURL(r *http.Request) string {
	return m.publicBaseURL(r) + "/auth/callback"
}

func (m *Manager) isSecureCookie(r *http.Request) bool {
	if m.cfg.InsecureCookies {
		return false
	}
	if strings.HasPrefix(m.cfg.PublicURL, "https://") {
		return true
	}
	return r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
}

func randomURLToken(n int) (string, error) {
	buf := make([]byte, n)
	if _, err := io.ReadFull(rand.Reader, buf); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

func claimInt64(v any) (int64, bool) {
	switch x := v.(type) {
	case float64:
		return int64(x), true
	case int64:
		return x, true
	case json.Number:
		n, err := x.Int64()
		return n, err == nil
	default:
		return 0, false
	}
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
