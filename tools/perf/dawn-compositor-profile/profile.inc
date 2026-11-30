class Training(Worker):
    def trial(self, variant, index):
        self.counters = self.work / 'counters'
        self.counters.mkdir()
        os.environ['GCOV_PREFIX'] = str(self.counters)
        os.environ['GCOV_PREFIX_STRIP'] = '2'
        return super().trial(variant,index)

    def wait_for_ack(self, name):
        until=time.monotonic()+5
        while not (self.counters/name).exists():
            live(*self.active)
            require(time.monotonic()<until, 'Training recorder did not acknowledge '+name)
            self.sleep(.01)

    def measure(self, scene):
        (self.counters/'start').touch(exist_ok=False)
        self.wait_for_ack('started')
        measurement=super().measure(scene)
        (self.counters/'stop').touch(exist_ok=False)
        self.wait_for_ack('dumped')
        dumps=list(self.counters.rglob('*.gcda'))
        require(len(dumps)==1 and dumps[0].name.endswith('GPU2D_Soft.cpp.gcda') and dumps[0].read_bytes()[:4]==b'adcg',
                'Expected one instrumented compositor counter file')
        measurement.update(profile_sha256=sha(dumps[0]),profile_filename=dumps[0].name,
                           profile_path=str(dumps[0]),profile_bytes=dumps[0].stat().st_size)
        return measurement
print(json.dumps(Training(JOB).run()))
