import PowerSimulations:
    open_store,
    HdfSimulationStore,
    HDF_FILENAME,
    SimulationStoreParams,
    ModelStoreParams,
    SimulationModelStoreRequirements,
    CacheFlushRules,
    KiB,
    MiB,
    GiB,
    STORE_CONTAINER_VARIABLES,
    initialize_problem_storage!,
    add_rule!,
    write_result!,
    read_result,
    has_dirty,
    get_cache_hit_percentage

function _initialize!(store, sim, variables, model_defs, cache_rules)
    models = OrderedDict{Symbol, ModelStoreParams}()
    model_reqs = Dict{Symbol, SimulationModelStoreRequirements}()
    num_param_containers = 0
    for model in keys(model_defs)
        execution_count = model_defs[model]["execution_count"]
        horizon = model_defs[model]["horizon"]
        num_rows = execution_count * sim["num_steps"]
        resolution = model_defs[model]["resolution"]
        interval = model_defs[model]["interval"]

        model_params = ModelStoreParams(
            execution_count,
            IS.time_period_conversion(horizon),
            IS.time_period_conversion(interval),
            IS.time_period_conversion(resolution),
            model_defs[model]["base_power"],
            model_defs[model]["system_uuid"],
        )
        reqs = SimulationModelStoreRequirements()
        horizon_count = horizon ÷ resolution
        for (key, array) in model_defs[model]["variables"]
            reqs.variables[key] = Dict(
                "columns" => model_defs[model]["names"],
                "dims" =>
                    (horizon_count, length(model_defs[model]["names"][1]), num_rows),
            )
            keep_in_cache = variables[key]["keep_in_cache"]
            add_rule!(cache_rules, model, key, keep_in_cache)
        end

        models[model] = model_params
        model_reqs[model] = reqs
        num_param_containers += length(reqs.variables)
    end

    params = SimulationStoreParams(
        sim["initial_time"],
        sim["step_resolution"],
        sim["num_steps"],
        models,
        # Emulation Model Store requirements. No tests yet
        OrderedDict(
            :Emulator => ModelStoreParams(
                100, # Num Executions
                IS.time_period_conversion(Hour(1)),
                IS.time_period_conversion(Minute(5)), # Interval
                IS.time_period_conversion(Minute(5)), # Resolution
                100.0,
                Base.UUID("4076af6c-e467-56ae-b986-b466b2749572"),
            ),
        ),
    )
    em_reqs = SimulationModelStoreRequirements()
    initialize_problem_storage!(store, params, model_reqs, em_reqs, cache_rules)
    return
end

function _run_sim_test(path, sim, variables, model_defs, cache_rules, seed)
    rng = MersenneTwister(seed)
    open_store(HdfSimulationStore, path, "w") do store
        sim_time = sim["initial_time"]
        _initialize!(store, sim, variables, model_defs, cache_rules)
        size_matches = true
        for _ in 1:sim["num_steps"]
            for model in keys(model_defs)
                model_time = sim_time
                for i in 1:model_defs[model]["execution_count"]
                    for key in keys(variables)
                        data = rand(rng, size(model_defs[model]["variables"][key])...)
                        columns = model_defs[model]["names"]
                        write_result!(
                            store,
                            model,
                            key,
                            model_time,
                            model_time,
                            Containers.DenseAxisArray(
                                permutedims(data),
                                columns,
                                1:size(data)[1],
                            ),
                        )
                        size_matches &=
                            PSI.get_size(store.cache) == PSI._compute_size(store.cache)
                        _verify_data(data, store, model, key, model_time, columns)
                    end

                    model_time += model_defs[model]["resolution"]
                end
            end

            sim_time += sim["step_resolution"]
        end
        @test size_matches

        for output_cache in values(store.cache.data)
            if PSI.should_keep_in_cache(output_cache)
                @test get_cache_hit_percentage(output_cache) == 100.0
            else
                @test get_cache_hit_percentage(output_cache) < 100.0
            end
        end

        flush(store)
        @test !has_dirty(store.cache)
        size_after_flush = PSI.get_size(store.cache)
        PSI.set_cache_flush_rules!(store, cache_rules)
        @test size_after_flush ==
              PSI.get_size(store.cache) ==
              PSI._compute_size(store.cache) > 0
    end
end

function _verify_read_results(path, sim, variables, model_defs, seed)
    rng = MersenneTwister(seed)
    open_store(HdfSimulationStore, path, "r") do store
        sim_time = sim["initial_time"]
        for _ in 1:sim["num_steps"]
            for model in keys(model_defs)
                model_time = sim_time
                for i in 1:model_defs[model]["execution_count"]
                    for key in keys(variables)
                        data = rand(rng, size(model_defs[model]["variables"][key])...)
                        columns = model_defs[model]["names"]
                        _verify_data(data, store, model, key, model_time, columns)
                    end

                    model_time += model_defs[model]["resolution"]
                end
            end

            sim_time += sim["step_resolution"]
        end

        for output_cache in values(store.cache.data)
            @test get_cache_hit_percentage(output_cache) == 0.0
        end
    end
end

function _verify_data(expected, store, model, name, time, columns::Tuple{Vector{Symbol}})
    expected_df = DataFrames.DataFrame(expected, columns[1])
    df = read_result(DataFrames.DataFrame, store, model, name, time)
    @test expected_df == df
end

@testset "Test SimulationStore 2-d arrays" begin
    sim = Dict(
        "initial_time" => Dates.DateTime("2020-01-01T00:00:00"),
        "step_resolution" => Dates.Hour(24),
        "num_steps" => 50,
    )
    variables = Dict(
        PSI.VariableKey(ActivePowerVariable, ThermalStandard) =>
            Dict("keep_in_cache" => true),
        PSI.VariableKey(ActivePowerVariable, RenewableDispatch) =>
            Dict("keep_in_cache" => true),
        PSI.VariableKey(ActivePowerVariable, InterruptiblePowerLoad) =>
            Dict("keep_in_cache" => false),
        PSI.VariableKey(ActivePowerVariable, RenewableNonDispatch) =>
            Dict("keep_in_cache" => false),
    )
    model_defs = OrderedDict(
        :ED => Dict(
            "execution_count" => 24,
            "horizon" => Hour(12),
            "names" => ([:dev1, :dev2, :dev3, :dev4, :dev5],),
            "variables" => Dict(x => ones(12, 5) for x in keys(variables)),
            "interval" => Dates.Hour(1),
            "resolution" => Dates.Hour(1),
            "base_power" => 100.0,
            "system_uuid" => Base.UUID("4076af6c-e467-56ae-b986-b466b2749572"),
        ),
        :UC => Dict(
            "execution_count" => 1,
            "horizon" => Hour(24),
            "names" => ([:dev1, :dev2, :dev3],),
            "variables" => Dict(x => ones(24, 3) for x in keys(variables)),
            "interval" => Dates.Hour(1),
            "resolution" => Dates.Hour(1),
            "base_power" => 100.0,
            "system_uuid" => Base.UUID("4076af6c-e467-56ae-b986-b466b2749572"),
        ),
    )
    cache_rules = CacheFlushRules(; max_size = 1 * MiB, min_flush_size = 4 * KiB)

    path = mktempdir()
    # Use this seed to produce the same randomly generated arrays for write and verify.
    seed = 1234
    _run_sim_test(path, sim, variables, model_defs, cache_rules, seed)
    _verify_read_results(path, sim, variables, model_defs, seed)
end

@testset "Test OptimizationOutputCache" begin
    key = PSI.OptimizationResultCacheKey(
        :ED,
        PSI.VariableKey(ActivePowerVariable, InterruptiblePowerLoad),
    )
    cache = PSI.OptimizationOutputCache(key, PSI.CacheFlushRule(true))
    @test !PSI.has_clean(cache)
    @test !PSI.is_dirty(cache, Dates.now())

    timestamp1 = Dates.DateTime("2020-01-01T00:00:00")
    timestamp2 = Dates.DateTime("2020-01-01T01:00:00")
    timestamp3 = Dates.DateTime("2020-01-01T02:00:00")
    timestamp4 = Dates.DateTime("2020-01-01T03:00:00")
    PSI.add_result!(cache, timestamp1, ones(2), false)
    @test PSI.is_dirty(cache, timestamp1)
    PSI.add_result!(cache, timestamp2, ones(2), false)
    @test PSI.is_dirty(cache, timestamp2)

    @test_throws IS.InvalidValue PSI.add_result!(cache, timestamp2, ones(2), false)

    @test length(cache.data) == 2
    @test length(cache.dirty_timestamps) == 2

    popfirst!(cache.dirty_timestamps)
    @test !PSI.is_dirty(cache, timestamp1)
    @test PSI.has_clean(cache)
    @test length(cache.data) == 2
    @test length(cache.dirty_timestamps) == 1

    PSI.add_result!(cache, timestamp3, ones(2), false)
    @test length(cache.data) == 3
    @test length(cache.dirty_timestamps) == 2

    PSI.add_result!(cache, timestamp4, ones(2), true)
    @test length(cache.data) == 3
    @test length(cache.dirty_timestamps) == 3

    popfirst!(cache.dirty_timestamps)
    @test PSI.has_clean(cache)

    empty!(cache.dirty_timestamps)
    empty!(cache)
    @test isempty(cache.data)
    @test isempty(cache.dirty_timestamps)

    PSI.add_result!(cache, timestamp1, ones(2), false)
    PSI.add_result!(cache, timestamp2, ones(2), false)
    PSI.discard_results!(cache, [timestamp1, timestamp2])
    @test isempty(cache.data)
end

@testset "Test OptimizationOutputCaches size tracking" begin
    rng = MersenneTwister(42)
    model = :ED
    specs = (
        (PSI.VariableKey(ActivePowerVariable, InterruptiblePowerLoad), true, 2),
        (PSI.VariableKey(ActivePowerVariable, RenewableDispatch), true, 3),
        (PSI.VariableKey(ActivePowerVariable, ThermalStandard), false, 5),
    )
    cache = PSI.OptimizationOutputCaches()
    mismatch = nothing
    function check_invariant!(op)
        if isnothing(mismatch) && PSI.get_size(cache) != PSI._compute_size(cache)
            mismatch = (op, PSI.get_size(cache), PSI._compute_size(cache))
        end
    end

    # Empty cache (no keys yet), then register per-key caches.
    check_invariant!(:init)
    for (k, keep, _) in specs
        PSI.add_output_cache!(cache, model, k, PSI.CacheFlushRule(keep))
        check_invariant!(:add_cache)
    end

    # Property check: incremental size matches full recomputation across randomized
    # appends, full-cache evictions / non-evictions, flushes, discards, replacements,
    # and clean empty!.
    t = Dates.DateTime("2020-01-01T00:00:00")
    for _ in 1:100
        k, keep, n = specs[rand(rng, 1:length(specs))]
        oc = PSI.get_output_cache(cache, model, k)
        r = rand(rng)
        if r < 0.55
            t += Dates.Hour(1)
            PSI.add_result!(cache, oc, t, ones(n), rand(rng, Bool))
            check_invariant!(:add_result)
        elseif r < 0.80 && PSI.has_dirty(oc)
            ts, _ = PSI.get_dirty_data_to_flush!(oc)
            check_invariant!(:flush)
            if !keep
                k_drop = rand(rng, 1:length(ts))
                PSI.discard_results!(cache, oc, ts[1:k_drop])
                check_invariant!(:discard)
            end
        elseif r < 0.92
            PSI.add_output_cache!(cache, model, k, PSI.CacheFlushRule(keep))
            check_invariant!(:replace_cache)
        else
            for c in values(cache.data)
                PSI.has_dirty(c) && PSI.get_dirty_data_to_flush!(c)
            end
            empty!(cache)
            check_invariant!(:empty)
        end
    end

    # Error-path edge cases: duplicate timestamp and partial-failure empty!.
    for (k, keep, _) in specs
        PSI.add_output_cache!(cache, model, k, PSI.CacheFlushRule(keep))
    end
    for (i, (k, _, n)) in enumerate(specs)
        t += Dates.Hour(1)
        oc = PSI.get_output_cache(cache, model, k)
        PSI.add_result!(cache, oc, t, ones(n), false)
        i < length(specs) && PSI.get_dirty_data_to_flush!(oc)
    end
    last_oc = PSI.get_output_cache(cache, model, specs[end][1])
    @test_throws IS.InvalidValue PSI.add_result!(
        cache,
        last_oc,
        t,
        ones(specs[end][3]),
        false,
    )
    check_invariant!(:duplicate_throw)

    @test_throws AssertionError empty!(cache)
    check_invariant!(:dirty_empty_throw)

    for c in values(cache.data)
        PSI.has_dirty(c) && PSI.get_dirty_data_to_flush!(c)
    end
    empty!(cache)
    check_invariant!(:final_empty)

    @test isnothing(mismatch)
    @test PSI.get_size(cache) == 0
end

# TODO: test optimizer stats
# TODO: unit tests of individual functions, size checks
# TODO: profiling of memory performance and GC
