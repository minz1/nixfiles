package ntfy

import (
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"sync"
	"time"
)

const maxBody = 16 << 10

type Message struct {
	ID       string `json:"id"`
	Time     int64  `json:"time"`
	Event    string `json:"event"`
	Topic    string `json:"topic"`
	Title    string `json:"title"`
	Message  string `json:"message"`
	Click    string `json:"click"`
	Username string `json:"username"`
}

type Server struct {
	topic    string
	username string
	password string
	now      func() time.Time

	mu       sync.Mutex
	messages []Message
}

func New(topic, username, password string, now func() time.Time) *Server {
	return &Server{topic: topic, username: username, password: password, now: now, messages: []Message{}}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /{$}", s.publish)
	mux.HandleFunc("GET /lab/messages", s.list)
	return http.MaxBytesHandler(mux, maxBody)
}

func (s *Server) allowed(r *http.Request) bool {
	username, password, ok := r.BasicAuth()
	return ok && username == s.username &&
		subtle.ConstantTimeCompare([]byte(password), []byte(s.password)) == 1
}

func (s *Server) publish(w http.ResponseWriter, r *http.Request) {
	var m Message
	if err := json.NewDecoder(r.Body).Decode(&m); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	if !s.allowed(r) || m.Topic != s.topic {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	reply(w, s.record(m))
}

func (s *Server) record(m Message) Message {
	s.mu.Lock()
	defer s.mu.Unlock()
	m.ID = fmt.Sprintf("lab%d", len(s.messages)+1)
	m.Time, m.Event, m.Username = s.now().Unix(), "message", s.username
	s.messages = append(s.messages, m)
	return m
}

func (s *Server) list(w http.ResponseWriter, _ *http.Request) {
	s.mu.Lock()
	recorded := slices.Clone(s.messages)
	s.mu.Unlock()
	reply(w, recorded)
}

func reply(w http.ResponseWriter, v any) {
	body, err := json.Marshal(v)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if _, err = w.Write(body); err != nil {
		return
	}
}
