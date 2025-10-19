function mcp_config_pools(oldss)
    local srv = mcp.backend
    
    -- Normal TKO backend (3 failures before TKO)
    local b1 = srv({
        label = "b1_tko_normal",
        host = "127.0.0.1",
        port = 11511,
        failuresuntiltko = 3,         -- 3 failures before TKO
        probedelayms = 1000,          -- 1 second probe delay for testing
        probedelaymaxms = 5000,       -- 5 second max delay
        disabletko = false,           -- TKO enabled
        enablecontinuoushealthcheck = false -- Disable for focused TKO testing
    })
    
    -- Quick TKO backend (1 failure before TKO)
    local b2 = srv({
        label = "b2_tko_quick",
        host = "127.0.0.1", 
        port = 11512,
        failuresuntiltko = 1,         -- Immediate TKO on first failure
        probedelayms = 500,           -- Fast probe for testing
        probedelaymaxms = 2000,
        disabletko = false,
        enablecontinuoushealthcheck = false
    })
    
    -- TKO disabled backend
    local b3 = srv({
        label = "b3_tko_disabled",
        host = "127.0.0.1",
        port = 11513,
        disabletko = true,            -- TKO disabled
        enablecontinuoushealthcheck = false
    })
    
    -- Dead backend for testing hard TKO
    local dead = srv({
        label = "dead_backend",
        host = "127.9.9.9",           -- Non-routable address
        port = 11999,
        failuresuntiltko = 1,
        probedelayms = 1000,
        probedelaymaxms = 5000,
        disabletko = false,
        enablecontinuoushealthcheck = false
    })
    
    local zones = {
        z1 = mcp.pool({b1}),
        z2 = mcp.pool({b2}),
        z3 = mcp.pool({b3}),
        z4 = mcp.pool({dead})
    }

    return zones
end

function new_basic(zones, func)
    local fgen = mcp.funcgen_new()
    local o = { t = {}, c = 0 }

    o.t.z1 = fgen:new_handle(zones.z1)
    o.t.z2 = fgen:new_handle(zones.z2)
    o.t.z3 = fgen:new_handle(zones.z3)
    o.t.z4 = fgen:new_handle(zones.z4)

    fgen:ready({ f = func, a = o})
    return fgen
end

function mcp_config_routes(zones)
    local map = {}

    map.tko = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z1)
        end
    end)

    map.quick = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z2)
        end
    end)

    map.disabled = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z3)
        end
    end)

    map.dead = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z4)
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