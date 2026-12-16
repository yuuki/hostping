// Package logging configures the zerolog logger shared by both binaries.
package logging

import (
	"log/slog"
	"os"

	"github.com/rs/zerolog"
	"github.com/rs/zerolog/log"
)

// Setup installs timestamped console output on stderr, as in rpingmesh.
func Setup() {
	log.Logger = zerolog.New(zerolog.ConsoleWriter{Out: os.Stderr, NoColor: true}).
		With().Timestamp().Logger().Level(zerolog.InfoLevel)
}

// Func is the injectable log callback the packages take: it receives one
// operator log line as a format and its arguments, like fmt.Printf. Infof is
// the one the binaries pass; tests pass their own to capture the lines. What
// a nil Func means is for the receiver to say.
type Func func(format string, args ...any)

// Infof adapts the existing injectable log callbacks to zerolog's info level.
// zerolog's Printf uses debug level, which would hide operator messages.
func Infof(format string, args ...any) {
	log.Info().Msgf(format, args...)
}

// Slog adapts dependencies that require slog to the same zerolog output.
func Slog() *slog.Logger {
	return slog.New(zerolog.NewSlogHandler(log.Logger))
}
