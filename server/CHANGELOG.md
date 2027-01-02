# HomeChat server releases

## v0.0.2

- Speech now streams at playback speeds from 0.25× to 2×. Changes to the web Speed slider take effect on the next turn.
- The server now handles speed adjustment and Opus encoding in Go. You can remove `VCHAT_FFMPEG_PATH` from your configuration and run the Linux binaries without FFmpeg.
- The Linux amd64 container image now uses Alpine 3.25.
