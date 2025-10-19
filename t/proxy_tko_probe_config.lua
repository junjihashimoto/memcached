function mcp_config_pools(oldss)
    local srv = mcp.backend
    
    -- Backend for testing periodic probes after TKO
    local probe_backend = srv({
        label = "probe_test_backend",
        host = "127.0.0.1",
        port = 11611,
        failuresuntiltko = 2,         -- 2 failures before TKO
        probedelayms = 1000,          -- 1 second initial probe delay
        probedelaymaxms = 5000,       -- 5 second max delay
        disabletko = false,           -- TKO enabled
        enablecontinuoushealthcheck = false -- Disable continuous for focused testing
    })
    
    -- Backend with continuous health checks
    local health_backend = srv({
        label = "health_check_backend", 
        host = "127.0.0.1",
        port = 11612,
        enablecontinuoushealthcheck = true,
        healthcheckintervalms = 1500,  -- 1.5 second health check interval
        failuresuntiltko = 3,
        probedelayms = 1000,
        disabletko = false
    })
    
    -- Backend for testing exponential backoff
    local backoff_backend = srv({
        label = "backoff_test_backend",
        host = "127.0.0.1", 
        port = 11613,
        failuresuntiltko = 3,
        probedelayms = 1000,          -- Start with 1 second
        probedelaymaxms = 10000,      -- Max 10 seconds
        disabletko = false,
        enablecontinuoushealthcheck = false
    })
    
    local zones = {
        z1 = mcp.pool({probe_backend}),
        z2 = mcp.pool({health_backend}),
        z3 = mcp.pool({backoff_backend})
    }

    return zones
end

function new_basic(zones, func)
    local fgen = mcp.funcgen_new()
    local o = { t = {}, c = 0 }

    o.t.z1 = fgen:new_handle(zones.z1)
    o.t.z2 = fgen:new_handle(zones.z2)
    o.t.z3 = fgen:new_handle(zones.z3)

    fgen:ready({ f = func, a = o})
    return fgen
end

function mcp_config_routes(zones)
    local map = {}

    map.probe = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z1)
        end
    end)

    map.health = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z2)
        end
    end)

    map.backoff = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z3)
        end
    end)

    local def_fg = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z1)
        end
    end)

    mcp.attach(mcp.CMD_ANY_STORAGE, mcp.router_new({
        map = map, 
        mode = "anchor", 
        start = "_", 
        stop = "_", 
        default = def_fg
    }))
end