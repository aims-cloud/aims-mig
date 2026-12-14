//go:build windows

package fileutil

// syncDir is a no-op on Windows: directories cannot be opened for syncing,
// and MoveFileEx already replaces the target atomically.
func syncDir(dir string) error { return nil }
