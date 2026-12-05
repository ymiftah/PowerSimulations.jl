@testset "Parallel-branch multiplier rows are populated per-branch (no NaN)" begin
    # Regression coverage for the multiplier-axis bug where parallel branches
    # sharing a time-series UUID had their multipliers written to the wrong row
    # of the device-name-keyed multiplier array, leaving the other branch's row
    # at the construction-time NaN fill.
    line_device_model = DeviceModel(
        Line,
        StaticBranch;
        time_series_names = Dict(
            BranchRatingTimeSeriesParameter => "branch_rating",
        ),
    )

    branches_with_rating_ts = ["1", "2", "6"]
    rating_factors = vcat([fill(x, 6) for x in [0.99, 0.98, 1.0, 0.95]]...)

    for parallel_line_name in ["1", "2", "3"]
        sys = PSB.build_system(PSITestSystems, "c_sys5")
        line_to_add_parallel = get_component(Line, sys, parallel_line_name)
        add_equivalent_ac_transmission_with_parallel_circuits!(
            sys,
            line_to_add_parallel,
            PSY.Line,
        )
        add_branch_rating_time_series_to_system!(
            sys,
            branches_with_rating_ts,
            2,
            rating_factors;
            initial_date = "2024-01-01",
        )

        template = get_thermal_dispatch_template_network(
            NetworkModel(PTDFPowerModel; PTDF_matrix = PTDF(sys)),
        )
        set_device_model!(template, line_device_model)
        ps_model = DecisionModel(template, sys; optimizer = HiGHS_optimizer)

        @test build!(ps_model; output_dir = mktempdir(; cleanup = true)) ==
              PSI.ModelBuildStatus.BUILT

        container = PSI.get_optimization_container(ps_model)
        param_key = PSI.ParameterKey(BranchRatingTimeSeriesParameter, Line)
        param_container = PSI.get_parameter(container, param_key)
        mult_array = PSI.get_multiplier_array(param_container)
        device_name_axis = axes(mult_array)[1]

        # Every device row in the multiplier array must be fully populated for
        # branches that actually carry the time series — no rows left at the
        # NaN sentinel from the fill! at construction time.
        for name in device_name_axis
            row = mult_array[name, :]
            @test !any(isnan, row)
        end
    end
end

@testset "Series-chain reduction with branch rating time series builds and resolves multiplier" begin
    # Regression: a branch rating time series on a `PNM.BranchesSeries` reduction
    # used to resolve its multiplier via `PSY.get_rating`, whose generic `Device`
    # fallback throws `ArgumentError` for the wrapper — the build failed.
    line_device_model = DeviceModel(
        Line,
        StaticBranch;
        time_series_names = Dict(
            BranchRatingTimeSeriesParameter => "branch_rating",
        ),
    )

    branches_with_rating_ts = ["1", "2", "6"]
    rating_factors = vcat([fill(x, 6) for x in [0.99, 0.98, 1.0, 0.95]]...)

    for series_line_name in ["1", "2", "6"]
        sys = PSB.build_system(PSITestSystems, "c_sys5")
        line_to_make_series = get_component(Line, sys, series_line_name)
        add_equivalent_ac_transmission_with_series_parallel_circuits!(
            sys,
            line_to_make_series,
            PSY.Line,
        )
        add_branch_rating_time_series_to_system!(
            sys,
            branches_with_rating_ts,
            2,
            rating_factors;
            initial_date = "2024-01-01",
        )

        template = get_thermal_dispatch_template_network(
            NetworkModel(PTDFPowerModel; PTDF_matrix = PTDF(sys)),
        )
        set_device_model!(template, line_device_model)
        ps_model = DecisionModel(template, sys; optimizer = HiGHS_optimizer)

        @test build!(ps_model; output_dir = mktempdir(; cleanup = true)) ==
              PSI.ModelBuildStatus.BUILT

        container = PSI.get_optimization_container(ps_model)
        param_key = PSI.ParameterKey(BranchRatingTimeSeriesParameter, Line)
        param_container = PSI.get_parameter(container, param_key)
        mult_array = PSI.get_multiplier_array(param_container)

        # Multipliers must be finite, positive ratings — no NaN sentinel rows.
        for name in axes(mult_array)[1]
            row = mult_array[name, :]
            @test !any(isnan, row)
            @test all(v -> isfinite(v) && v > 0.0, row)
        end
    end
end

@testset "EmulationModel reduced branch parameter updates from the parallel series owner" begin
    # The series sits on one of two parallel lines; the reduced row must update across
    # EmulationModel steps regardless of which parallel sibling owns the series.
    for series_on_copy in (false, true)
        sys = PSB.build_system(
            PSITestSystems,
            "c_sys5";
            time_series_in_memory = true,
            force_build = true,
        )
        line_names_before = Set(PSY.get_name.(PSY.get_components(PSY.Line, sys)))
        add_equivalent_ac_transmission_with_parallel_circuits!(
            sys,
            PSY.get_component(PSY.Line, sys, "1"),
            PSY.Line,
        )
        copy_name = only(
            setdiff(PSY.get_name.(PSY.get_components(PSY.Line, sys)), line_names_before),
        )
        owner = PSY.get_component(PSY.Line, sys, series_on_copy ? copy_name : "1")
        executions = 3
        timestamps = range(DateTime("2024-01-01T00:00:00"); step = Hour(1), length = 4)
        ts = PSY.SingleTimeSeries(
            "branch_rating",
            TimeArray(timestamps, [0.9, 0.8, 1.0, 0.7]);
            scaling_factor_multiplier = PSY.get_rating,
        )
        PSY.add_time_series!(sys, owner, ts)

        template = ProblemTemplate(NetworkModel(PTDFPowerModel; PTDF_matrix = PTDF(sys)))
        set_device_model!(template, DeviceModel(ThermalStandard, ThermalBasicDispatch))
        set_device_model!(
            template,
            DeviceModel(
                Line,
                StaticBranch;
                time_series_names = Dict(
                    BranchRatingTimeSeriesParameter => "branch_rating",
                ),
            ),
        )
        model = EmulationModel(template, sys; optimizer = HiGHS_optimizer)
        @test build!(
            model;
            executions = executions,
            output_dir = mktempdir(; cleanup = true),
        ) == PSI.ModelBuildStatus.BUILT
        @test run!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED

        container = PSI.get_optimization_container(model)
        key = PSI.ParameterKey(BranchRatingTimeSeriesParameter, Line)
        multipliers = PSI.get_multiplier_array(PSI.get_parameter(container, key))
        values = read_parameter(OptimizationProblemResults(model), key)
        expected = PSY.get_time_series_values(
            PSY.SingleTimeSeries,
            owner,
            "branch_rating";
            start_time = PSI.get_initial_time(model),
            len = executions,
            ignore_scaling_factors = true,
        )
        reduced_name = only(axes(multipliers)[1])
        @test values[values.name .== reduced_name, :value] ==
              expected .* multipliers[reduced_name, 1] .* PSY.get_base_power(sys)
    end
end
