import json
from pathlib import Path
import tempfile
import unittest
from auto_movies import validate_renderer_capabilities


class MovieBuildCapabilityTests(unittest.TestCase):
    def test_actual_renderer_must_contain_every_required_decoder(self):
        required = ['fmv_packed_color', 'fmv_video_decode', 'fmv_vx_decode']
        with tempfile.TemporaryDirectory() as directory:
            kit = Path(directory)
            helper = kit / 'support/nds_hybrid_3d_service'
            helper.parent.mkdir()
            for missing in [None, *required, 'invalid-output', 'failed-command']:
                features = {name: int(name != missing) for name in required}
                output = 'invalid' if missing == 'invalid-output' else json.dumps(features)
                helper.write_text("#!/bin/sh\n[ \"$1\" = --build-capabilities ] || exit 20\n"
                                  + "printf '%s\\n' '" + output + "'\n"
                                  + ('exit 1\n' if missing == 'failed-command' else ''))
                helper.chmod(0o755)
                with self.subTest(missing=missing):
                    if missing is None:
                        validate_renderer_capabilities(kit, {'required_renderer_capabilities': required})
                    else:
                        with self.assertRaises(ValueError):
                            validate_renderer_capabilities(kit, {'required_renderer_capabilities': required})


if __name__ == '__main__':
    unittest.main()
