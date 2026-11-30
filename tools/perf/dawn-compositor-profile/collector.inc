extern "C" void __gcov_reset();
extern "C" void __gcov_dump();

// Training helper only. Calls run on the replay thread between packets.
static void collectCompositorCounters()
{
    static const char* prefix = std::getenv("GCOV_PREFIX");
    static unsigned packets = 0;
    static unsigned phase = 0;
    if (!prefix || phase == 2 || (++packets & 15) != 0) return;
    const std::string dir(prefix);
    const std::string request = dir + (phase ? "/stop" : "/start");
    if (access(request.c_str(), F_OK)) return;
    if (phase == 0) __gcov_reset();
    else __gcov_dump();
    const std::string path = dir + (phase ? "/dumped" : "/started");
    FILE* ack = std::fopen(path.c_str(), "wx");
    if (!ack || std::fclose(ack)) std::abort();
    ++phase;
}
