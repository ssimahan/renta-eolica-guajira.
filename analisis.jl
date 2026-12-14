using CSV, DataFrames, Statistics, LinearAlgebra, XLSX, Plots, Printf

const LUGARES = ["Riohacha", "Uribia", "Manaure"]
const COLORES = ["#355C83", "#C79548", "#197F75"]
const ARCHIVOS = [
    "POWER_Point_Hourly_20230101_20231231_011d54N_072d91W_LST.csv",
    "POWER_Point_Hourly_20230101_20231231_011d71N_072d27W_LST.csv",
    "POWER_Point_Hourly_20230101_20231231_011d78N_072d44W_LST.csv"
]

const TECNICAS = [
    (nombre="A", potencia=2.0, nominal=12.0, inversion=3_000_000.0, mantenimiento=60_000.0),
    (nombre="B", potencia=2.0, nominal=10.0, inversion=4_700_000.0, mantenimiento=75_000.0)
]

const VIDA = 20
const REFERENCIA = 0.08
const TASAS = 0.0:0.0025:0.35

frc(r) = iszero(r) ? 1/VIDA : r/(1-(1+r)^(-VIDA))
potencia(v, t) = v < 3 || v >= 25 ? 0.0 :
                 v < t.nominal ? t.potencia*(v^3-27)/(t.nominal^3-27) : t.potencia

function umbral(f)
    a, b = 0.0, 0.35
    fa = f(a)
    fa*f(b) > 0 && return missing
    for _ in 1:60
        m = (a+b)/2
        if fa*f(m) <= 0
            b = m
        else
            a, fa = m, f(m)
        end
    end
    return (a+b)/2
end

function cuentas_dane(ruta, salida)
    libro = XLSX.readxlsx(ruta)
    oferta, uso = libro["Cuadro 41"], libro["Cuadro 42"]
    numero(x) = x isa Real ? Float64(x) : 0.0
    codigo(x) = x isa Real ? lpad(string(Int(x)), 6, '0') : strip(string(x))

    filas_o = Dict(codigo(oferta[f,1]) => f for f in 14:407)
    filas_u = Dict(codigo(uso[f,1]) => f for f in 15:410)
    codigos = [codigo(oferta[f,1]) for f in 14:407]
    @assert length(codigos) == length(unique(codigos)) == 394
    @assert all(haskey(filas_u,c) for c in codigos)

    V = [numero(oferta[filas_o[c],j]) for c in codigos, j in 11:71]
    Z = [numero(uso[filas_u[c],j]) for c in codigos, j in 6:66]
    X = [numero(uso[412,j]) for j in 6:66]
    CI = [numero(uso[411,j]) for j in 6:66]
    VA = [numero(uso[413,j]) for j in 6:66]

    D = zeros(61, 394)
    for k in eachindex(codigos)
        q = sum(V[k,:])
        q > 0 && (D[:,k] .= V[k,:] ./ q)
    end
    A = (D*Z) ./ reshape(X,1,61)
    @assert isapprox(sum(Z[:,35]),CI[35]; atol=1e-6)
    @assert isapprox(X[35],CI[35]+VA[35]; atol=1e-6)
    @assert X[35] == 97698 && CI[35] == 55620

    matriz = DataFrame(A, :auto)
    insertcols!(matriz, 1, :Industria => collect(1:61))
    CSV.write(joinpath(salida,"matriz_monetaria_DANE.csv"),matriz)
    return (produccion=X[35], insumos=CI[35], valor_agregado=VA[35],
            actividades=61, radio_espectral=maximum(abs.(eigvals(A))))
end

function main()
    carpeta = joinpath(@__DIR__, "datos")
    destino = joinpath(@__DIR__, "resultados")
    mkpath(destino)
    gr()
    default(size=(940,550), fontfamily="Computer Modern", dpi=200,
            gridalpha=0.15, linewidth=2.5, framestyle=:box)

    datos = Dict{String,DataFrame}()
    energia = Dict{Tuple{String,String},Float64}()
    viento = DataFrame(Ubicacion=String[],Media=Float64[],Minimo=Float64[],
                       Maximo=Float64[],Desviacion=Float64[])
    mensual = DataFrame(Mes=1:12)

    for (lugar, archivo) in zip(LUGARES, ARCHIVOS)
        d = CSV.read(joinpath(carpeta, archivo), DataFrame; header=10)
        @assert nrow(d) == 8760 && all(d.YEAR .== 2023)
        @assert !any(ismissing, d.WS50M) && all(d.WS50M .>= 0)
        datos[lugar] = d
        v = d.WS50M
        push!(viento, (lugar,mean(v),minimum(v),maximum(v),std(v)))
        mensual[!,lugar] = [mean(v[d.MO .== m]) for m in 1:12]
        for t in TECNICAS
            energia[(lugar,t.nombre)] = sum(x -> potencia(x,t), v)
        end
    end

    costo_financiero(s,t,r) = (t.inversion*frc(r)+t.mantenimiento)/energia[(s,t.nombre)]

    # El bien compuesto es el numerario. La tecnología y los costos son hipotéticos.
    a = 0.30
    horas_M = (1-(1+REFERENCIA)*a)/25.0
    salario(r) = (1-(1+r)*a)/horas_M
    materiales(t) = 0.70*t.mantenimiento/(1+REFERENCIA)
    trabajo(t) = 0.30*t.mantenimiento/25.0
    costo(s,t,r) = ((1+r)*materiales(t)+salario(r)*trabajo(t)+
                    t.inversion*frc(r))/energia[(s,t.nombre)]

    tabla = DataFrame(Ubicacion=String[], Tecnica=String[], Energia_MWh=Float64[],
                      Factor_capacidad=Float64[], Costo_USD_MWh=Float64[])
    for s in LUGARES, t in TECNICAS
        e = energia[(s,t.nombre)]
        push!(tabla,(s,t.nombre,e,e/(8760*t.potencia),costo(s,t,REFERENCIA)))
        @assert isapprox(costo(s,t,REFERENCIA),costo_financiero(s,t,REFERENCIA);atol=1e-8)
    end

    resultados = DataFrame(Ubicacion=String[], Tecnica=String[],
                           Precio_USD_MWh=Float64[], Excedente_USD_anio=Float64[])
    series = DataFrame(Ubicacion=String[], Tasa=Float64[],
                       Diferencia_financiera=Float64[], Diferencia_modelo=Float64[],
                       Excedente_anual=Float64[])

    for r in TASAS
        minimos = [minimum(costo(s,t,r) for t in TECNICAS) for s in LUGARES]
        precio = maximum(minimos)  # Se supone que las tres ubicaciones producen.
        for s in LUGARES
            ingresos_netos = [precio*energia[(s,t.nombre)] -
                              costo(s,t,r)*energia[(s,t.nombre)] for t in TECNICAS]
            j = argmax(ingresos_netos)
            excedente = max(0.0, ingresos_netos[j])
            if isapprox(r, REFERENCIA; atol=1e-10)
                push!(resultados,(s,TECNICAS[j].nombre,precio,excedente))
            end
            push!(series,(s,r,
                costo_financiero(s,TECNICAS[2],r)-costo_financiero(s,TECNICAS[1],r),
                costo(s,TECNICAS[2],r)-costo(s,TECNICAS[1],r),
                excedente))
        end
    end

    umbrales = DataFrame(Ubicacion=String[], Financiero=Union{Missing,Float64}[],
                         Modelo=Union{Missing,Float64}[])
    for s in LUGARES
        f(r) = costo_financiero(s,TECNICAS[2],r)-costo_financiero(s,TECNICAS[1],r)
        g(r) = costo(s,TECNICAS[2],r)-costo(s,TECNICAS[1],r)
        push!(umbrales,(s,umbral(f),umbral(g)))
    end

    cuentas = cuentas_dane(joinpath(carpeta,
        "anex-CuentasNalANuales-OfertaUtilizacionPreciosCorrientes-2024p.xlsx"),destino)

    for (nombre, d) in [("viento.csv",viento),("produccion_costos.csv",tabla),
                         ("excedentes.csv",resultados),("sensibilidad.csv",series),
                         ("cambio_tecnica.csv",umbrales)]
        CSV.write(joinpath(destino,nombre),d)
    end

    meses = ["Ene","Feb","Mar","Abr","May","Jun","Jul","Ago","Sep","Oct","Nov","Dic"]
    p1 = plot(xlabel="Mes",ylabel="Velocidad a 50 m (m/s)",
              title="Velocidad media mensual del viento | 2023",xticks=(1:12,meses),
              legend=:top,legend_columns=3)
    p2 = plot(xlabel="Tasa uniforme de ganancia (%)",
              ylabel="Costo B - costo A (M/MWh)",
              title="Costos unitarios y tasa de ganancia",legend=:topright)
    for (i,s) in enumerate(LUGARES)
        plot!(p1,1:12,mensual[!,s];color=COLORES[i],label=s,marker=:circle,markersize=3)
        d = filter(:Ubicacion => ==(s),series)
        plot!(p2,100 .* d.Tasa,d.Diferencia_modelo;color=COLORES[i],label=s)
    end
    hline!(p2,[0];label="Indiferencia",color=:black,linestyle=:dash)
    rentas = [only(resultados.Excedente_USD_anio[resultados.Ubicacion .== s]) for s in LUGARES]
    p3 = bar(LUGARES,rentas ./ 1000;color=COLORES,label="",
             ylabel="Miles de unidades M por parcela y año",
             title="Excedente territorial potencial | 8 %",legend=false)

    for (nombre,p) in [("01_viento_mensual",p1),("02_cambio_tecnica",p2),
                       ("03_excedentes",p3)]
        savefig(p,joinpath(destino,nombre*".pdf"))
        savefig(p,joinpath(destino,nombre*".png"))
    end

    println("\nCostos por técnica (8 %):")
    show(stdout, MIME("text/plain"), tabla); println()
    println("\nExcedentes territoriales (8 %):")
    show(stdout, MIME("text/plain"), resultados); println()
    println("\nCambios de técnica:")
    show(stdout, MIME("text/plain"), umbrales); println()
    @printf("\nDANE: X=%.0f, CI=%.0f, VA=%.0f; ρ(A)=%.6f\n",
            cuentas.produccion,cuentas.insumos,cuentas.valor_agregado,cuentas.radio_espectral)
    println("\nArchivos generados en: ",destino)
end

main()
