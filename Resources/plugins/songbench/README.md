# SongBench plugin

Scores a song file from 1 to 10 on seven dimensions and writes the scores into the file. Follows the plugin specification (`docs/PLUGINS.md`, protocol 1).

## `evaluate.song`

**Params**

| Name | Type | Default | Meaning |
|---|---|---|---|
| `audio_path` | string | required | Absolute path of an MP3, WAV, M4A or FLAC file |

**Files written**

`audio_path` itself: the scores as `SB_*` tags. Existing `SB_*` tags are replaced; every other tag is kept.

| Format | Where |
|---|---|
| MP3, WAV | ID3v2.4 `TXXX` frames |
| M4A | `----:com.apple.iTunes:SB_*` atoms |
| FLAC | Vorbis comments |

Tag names: `SB_SCORE_OVERALL`, `SB_MELODY`, `SB_ARRANGEMENT`, `SB_MUSICALITY`, `SB_VOCAL`, `SB_INSTRUMENTAL`, `SB_MIXING`, `SB_STRUCTURE`, `SB_EVALUATOR_VERSION`. Values are rounded to 3 decimals.

The file is changed on a copy, which replaces the original only after the audio reads back unchanged and every tag reads back.

**Result** (`"schema": "evaluate.song/2"`)

```json
{
  "schema": "evaluate.song/2",
  "audio_path": "/abs/path/song.mp3",
  "scores": {"melody": 7.5, "arrangement": 7.2, "musicality": 7.8, "vocal": 6.9,
             "instrumental": 8.0, "mixing": 7.4, "structure": 7.6},
  "overall": 7.486,
  "evaluator_version": "songbench-reference-cpu-v1",
  "device": "cpu",
  "tags": {"SB_SCORE_OVERALL": "7.486", "SB_MELODY": "7.5", "...": "..."},
  "tags_written": true,
  "elapsed_sec": 9.4
}
```

If the scores were computed but the file could not be changed, `tags_written` is `false`, `tag_error` holds the reason and the file is untouched. The scores are still valid.

**Errors**: `-32001` weights not set up; `-32002` file missing, empty or not decodable; `-32004` the model produced an invalid score.

**Command line**: `plugin.py evaluate.song song.mp3` prints the same result JSON.
