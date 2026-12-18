-- Flux can't see the GPU, which is on the host, and would warn about it for each job.
if shell.options["gpu-affinity"] == nil then
    shell.options["gpu-affinity"] = "off"
end
