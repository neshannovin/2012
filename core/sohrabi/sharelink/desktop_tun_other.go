//go:build !windows

package sharelink

import (
    "context"
    "errors"
)

func CheckDesktopTunnel() error { return errors.New("Windows TUN is not available on this platform") }
func OpenDesktopTunnel(context.Context,string,int,bool) (*Session,error) { return nil,CheckDesktopTunnel() }
