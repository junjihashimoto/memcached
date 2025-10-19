function mcp_config_pools(oldss)
    local srv = mcp.backend
    
    -- Backends for testing
    local b1 = srv('b1', '127.0.0.1', 11711)
    local b2 = srv('b2', '127.0.0.1', 11712)
    local b3 = srv('b3', '127.0.0.1', 11713)
    
    local zones = {
        z1 = mcp.pool({b1}),
        z2 = mcp.pool({b2}),
        z3 = mcp.pool({b3}),
        multi = mcp.pool({b1, b2})
    }

    return zones
end

function new_basic(zones, func)
    local fgen = mcp.funcgen_new()
    local o = { t = {}, c = 0 }

    o.t.z1 = fgen:new_handle(zones.z1)
    o.t.z2 = fgen:new_handle(zones.z2)
    o.t.z3 = fgen:new_handle(zones.z3)
    o.t.multi = fgen:new_handle(zones.multi)

    fgen:ready({ f = func, a = o})
    return fgen
end

function mcp_config_routes(zones)
    local map = {}

    map.single = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.z1)
        end
    end)

    map.multi = new_basic(zones, function(rctx, a)
        return function(r)
            return rctx:enqueue_and_wait(r, a.t.multi)
        end
    end)

    map.disabled = new_basic(zones, function(rctx, a)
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