/* =====================================================================================
   RF26 - Días de vacaciones pendientes NO gozados de un EXcolaborador (Sistema de Liquidaciones)

   Base: reporte_bajas_dias_pendientes.sql (misma regla de saldo a la fecha de baja).
   Una sola fila por número de empleado, y SOLO si su último periodo de servicio está
   terminado con fecha de baja hoy o anterior (Criterio 3: baja activa). Si no, 0 filas.

   Parámetros (BI Publisher)
     :p_worker_number     número de empleado (obligatorio). Se busca por worker_number (el número
                          de empleado) o por person_number: en altas HCM son distintos (100…).
     :p_meses_vigencia    meses de vigencia legal desde la GENERACIÓN del derecho
                          (opcional, default 18, LFT)

   Conceptos (Criterio 1) - sin Beneficio Directivo (Criterio 4)
     DIAS_ANIVERSARIO           plan Antigüedad/Decisión del aniversario cumplido
     DIAS_PERIODOS_ANTERIORES   plan "Pendientes del año pasado". Esos días se generaron en el
                                aniversario ANTERIOR (ciclo_ini - 12 meses); se pagan solo si la
                                baja ocurre antes de generación + p_meses_vigencia (Criterio 2).
                                Con 18 meses la fecha límite = aniversario cumplido + 6 meses - 1,
                                que coincide con la vigencia del plan en Oracle.
     DIAS_ADICIONALES           plan Días Adicionales (asignados por el jefe directo)
     TOTAL_PENDIENTES           suma de los tres

   Columnas (Mule las lee POR NOMBRE)
     NUMERO_EMPLEADO · PERSON_ID · NOMBRE · FECHA_BAJA · FECHA_ANIVERSARIO · FECHA_LIMITE_ANTERIORES
     DIAS_ANIVERSARIO · DIAS_PERIODOS_ANTERIORES · DIAS_ADICIONALES · TOTAL_PENDIENTES
   ===================================================================================== */
WITH PARAMS AS (
    SELECT
        TRIM(:p_worker_number)                                   AS worker_number,
        NVL(TO_NUMBER(:p_meses_vigencia), 18)                    AS meses_vigencia
    FROM dual
),
BAJA AS (
    /* Último periodo de servicio, terminado con fecha de baja <= hoy */
    SELECT /*+ MATERIALIZE */
        ppos.person_id,
        ppos.period_of_service_id,
        TRUNC(ppos.date_start)                              AS date_start,
        TRUNC(NVL(ppos.adjusted_svc_date, ppos.date_start)) AS fecha_svc,
        TRUNC(ppos.actual_termination_date)                 AS fecha_baja,
        NVL(ppos.worker_number, papf.person_number)         AS num_empleado
    FROM PARAMS p
    INNER JOIN (
        SELECT s.*,
               ROW_NUMBER() OVER (PARTITION BY s.person_id
                                  ORDER BY s.date_start DESC, s.period_of_service_id DESC) AS rn_periodo
        FROM per_periods_of_service s
        /* Persona por número de empleado (worker_number) o por person_number */
        WHERE s.person_id IN (
            SELECT s2.person_id FROM per_periods_of_service s2, PARAMS p2 WHERE s2.worker_number = p2.worker_number
            UNION
            SELECT pp.person_id FROM per_all_people_f pp, PARAMS p2 WHERE UPPER(pp.person_number) = UPPER(p2.worker_number)  /* índice UPPER(PERSON_NUMBER) */
        )
    ) ppos
        ON ppos.rn_periodo = 1
    INNER JOIN per_all_people_f papf
        ON papf.person_id = ppos.person_id
    WHERE p.worker_number IS NOT NULL
      AND ppos.actual_termination_date IS NOT NULL
      AND TRUNC(ppos.actual_termination_date) <= TRUNC(SYSDATE)
      AND TRUNC(ppos.actual_termination_date) BETWEEN papf.effective_start_date AND papf.effective_end_date
),
EMPLEADO_BASE AS (
    SELECT /*+ MATERIALIZE */
        b.person_id,
        b.period_of_service_id,
        b.date_start,
        b.fecha_baja,
        b.num_empleado,
        ppnf.full_name,
        /* Aniversario cumplido (inicio del ciclo que contiene la baja) */
        ADD_MONTHS(b.fecha_svc, 12 * FLOOR(MONTHS_BETWEEN(b.fecha_baja, b.fecha_svc) / 12)) AS ciclo_ini,
        /* Vigencia legal de los días de periodos anteriores: generados en el aniversario
           anterior (ciclo_ini - 12 meses) + meses_vigencia */
        ADD_MONTHS(
            ADD_MONTHS(b.fecha_svc, 12 * FLOOR(MONTHS_BETWEEN(b.fecha_baja, b.fecha_svc) / 12)),
            p.meses_vigencia - 12) - 1                                                     AS limite_anteriores
    FROM BAJA b
    CROSS JOIN PARAMS p
    LEFT JOIN per_person_names_f ppnf
        ON ppnf.person_id = b.person_id
       AND ppnf.name_type = 'GLOBAL'
       AND b.fecha_baja BETWEEN ppnf.effective_start_date AND ppnf.effective_end_date
),
PLANES AS (
    /* Misma clasificación que reporte_vacaciones_18_columnas.sql */
    SELECT /*+ MATERIALIZE */ absence_plan_id, categoria
    FROM (
        SELECT
            plan_tl.absence_plan_id,
            CASE
                WHEN UPPER(plan_tl.name) LIKE '%DIRECTIVO%' THEN 'DIRECTIVO'
                WHEN UPPER(plan_tl.name) LIKE '%PENDIENTE%' THEN 'PENDIENTE'
                WHEN UPPER(plan_tl.name) LIKE '%ADICIONAL%' THEN 'ADICIONAL'
                WHEN UPPER(plan_tl.name) LIKE '%DECISI%'
                  OR UPPER(plan_tl.name) LIKE '%ANTIG%'     THEN 'DECISION'
            END AS categoria,
            ROW_NUMBER() OVER (PARTITION BY plan_tl.absence_plan_id
                               ORDER BY plan_tl.effective_end_date DESC) AS rn
        FROM anc_absence_plans_f_tl plan_tl
        WHERE plan_tl.language = USERENV('LANG')
    )
    WHERE categoria IS NOT NULL
      AND rn = 1
),
SALDO_SEL AS (
    /* Una fila por plan: la fila de acumulación que cubre la fecha de baja */
    SELECT person_id, categoria, end_bal, accrual_period
    FROM (
        SELECT
            acc.person_id,
            pl.categoria,
            acc.end_bal,
            acc.accrual_period,
            ROW_NUMBER() OVER (
                PARTITION BY acc.person_id, acc.plan_id
                ORDER BY CASE WHEN acc.accrual_period >= eb.fecha_baja THEN 0 ELSE 1 END,
                         CASE WHEN acc.accrual_period >= eb.fecha_baja THEN acc.accrual_period END ASC,
                         acc.accrual_period DESC,
                         acc.last_update_date DESC) AS rn
        FROM EMPLEADO_BASE eb
        INNER JOIN anc_per_accrual_entries acc
            ON acc.person_id = eb.person_id
           AND acc.accrual_period >= eb.date_start
           AND acc.accrual_period <= ADD_MONTHS(TRUNC(eb.fecha_baja, 'YYYY'), 12) - 1
        INNER JOIN PLANES pl
            ON pl.absence_plan_id = acc.plan_id
    )
    WHERE rn = 1
),
SALDO_CAT AS (
    SELECT person_id, categoria, SUM(end_bal) AS end_bal, MAX(accrual_period) AS periodo_r
    FROM SALDO_SEL
    GROUP BY person_id, categoria
),
REINTEGRO AS (
    /* Solicitudes que inician DESPUÉS de la baja y que la fila usada sí descontó
       (misma regla que reporte_bajas_dias_pendientes.sql) */
    SELECT a.person_id, a.categoria, SUM(a.duration) AS dias
    FROM (
        SELECT abs.per_absence_entry_id, abs.person_id, abs.start_date, abs.duration,
               MAX(pl.categoria) AS categoria
        FROM EMPLEADO_BASE eb
        INNER JOIN anc_per_abs_entries abs
            ON abs.person_id = eb.person_id
           AND abs.start_date > eb.fecha_baja
        INNER JOIN anc_per_abs_plan_entries plan_ent
            ON plan_ent.per_absence_entry_id = abs.per_absence_entry_id
        INNER JOIN PLANES pl
            ON pl.absence_plan_id = plan_ent.absence_plan_id
        WHERE abs.approval_status_cd IN ('APPROVED', 'AWAITING')
          AND NVL(abs.absence_status_cd, 'X') NOT IN ('ORA_WITHDRAWN', 'WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
        GROUP BY abs.per_absence_entry_id, abs.person_id, abs.start_date, abs.duration
    ) a
    INNER JOIN SALDO_CAT sc
        ON sc.person_id = a.person_id
       AND sc.categoria = a.categoria
       AND a.start_date <= sc.periodo_r
    GROUP BY a.person_id, a.categoria
),
POR_CATEGORIA AS (
    SELECT person_id, categoria, SUM(dias) AS dias
    FROM (
        SELECT person_id, categoria, end_bal AS dias FROM SALDO_CAT
        UNION ALL
        SELECT person_id, categoria, dias           FROM REINTEGRO
    )
    GROUP BY person_id, categoria
),
DIAS AS (
    SELECT
        eb.person_id,
        NVL(SUM(CASE WHEN c.categoria = 'DECISION'  THEN c.dias END), 0)                AS dias_aniversario,
        NVL(SUM(CASE WHEN c.categoria = 'PENDIENTE' AND eb.fecha_baja <= eb.limite_anteriores
                     THEN c.dias END), 0)                                                AS dias_anteriores,
        NVL(SUM(CASE WHEN c.categoria = 'ADICIONAL' THEN c.dias END), 0)                AS dias_adicionales
    FROM EMPLEADO_BASE eb
    LEFT JOIN POR_CATEGORIA c
        ON c.person_id = eb.person_id
    GROUP BY eb.person_id
)
SELECT
    eb.num_empleado                                           AS "NUMERO_EMPLEADO",
    eb.person_id                                              AS "PERSON_ID",
    eb.full_name                                              AS "NOMBRE",
    TO_CHAR(eb.fecha_baja, 'YYYY-MM-DD')                      AS "FECHA_BAJA",
    TO_CHAR(eb.ciclo_ini, 'YYYY-MM-DD')                       AS "FECHA_ANIVERSARIO",
    TO_CHAR(eb.limite_anteriores, 'YYYY-MM-DD')               AS "FECHA_LIMITE_ANTERIORES",
    GREATEST(d.dias_aniversario, 0)                           AS "DIAS_ANIVERSARIO",
    GREATEST(d.dias_anteriores, 0)                            AS "DIAS_PERIODOS_ANTERIORES",
    GREATEST(d.dias_adicionales, 0)                           AS "DIAS_ADICIONALES",
    GREATEST(d.dias_aniversario, 0) + GREATEST(d.dias_anteriores, 0)
        + GREATEST(d.dias_adicionales, 0)                     AS "TOTAL_PENDIENTES"
FROM EMPLEADO_BASE eb
LEFT JOIN DIAS d
    ON d.person_id = eb.person_id
