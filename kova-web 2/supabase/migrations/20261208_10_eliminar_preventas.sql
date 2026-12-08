-- =============================================================================
-- KOVA · Migración 10 — Eliminar preventas cerradas desde el panel
--
-- admin_campaign_delete(id, 'ELIMINAR') elimina una preventa que ya terminó.
--   · Solo owner/admin (is_admin). Exige escribir ELIMINAR para confirmar (también lo pide el panel).
--   · Solo campañas cerradas o archivadas (o activas/pausadas cuya fecha de cierre ya pasó).
--   · Sus productos vuelven a venta normal (sale_mode 'preorder' → 'normal'), salvo que estén en
--     otra preventa activa o pausada.
--   · Los pedidos NO se tocan: si la campaña tiene pedidos (de cualquier estado), la campaña se
--     conserva archivada y sin productos para que los pedidos, la producción y el panel de
--     resultados sigan mostrando su nombre. Si no tiene pedidos, se borra del todo.
--   · Al borrarla del todo se quita de los códigos promocionales; un código que solo servía para
--     esa preventa queda inactivo (si quedara sin campañas valdría para todas).
--   · Queda una copia completa en audit_logs (acción 'delete').
-- No modifica ni borra datos existentes al aplicarse.
-- =============================================================================

create or replace function public.admin_campaign_delete(p_id uuid, p_confirm text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  c public.preorder_campaigns;
  v_orders integer;
  v_keep boolean;
  v_released text[];
  v_promos text[];
  v_snapshot jsonb;
begin
  perform public._require_admin();
  if upper(btrim(coalesce(p_confirm, ''))) <> 'ELIMINAR' then perform public._fail('Escribe ELIMINAR para confirmar.'); end if;
  select * into c from public.preorder_campaigns where id = p_id for update;
  if c.id is null then perform public._fail('Campaña no encontrada.'); end if;
  if not (c.status in ('closed', 'archived')
          or (c.status in ('active', 'paused') and c.closes_at is not null and c.closes_at <= now())) then
    perform public._fail('Solo puedes eliminar una preventa cerrada. Ciérrala primero.');
  end if;

  v_snapshot := jsonb_build_object(
    'campaign', to_jsonb(c),
    'products', (select coalesce(jsonb_agg(to_jsonb(pp) order by pp.position), '[]'::jsonb) from public.preorder_products pp where pp.campaign_id = c.id),
    'limits', (select coalesce(jsonb_agg(to_jsonb(l)), '[]'::jsonb) from public.preorder_variant_limits l where l.campaign_id = c.id));

  -- 1. Productos que vuelven a venta normal: los de la campaña y los que se vendieron o reservaron en ella
  --    (aunque luego se hayan quitado de la lista), si no están en otra preventa activa o pausada.
  with prods as (
    select product_id from public.preorder_products where campaign_id = c.id
    union select product_id from public.order_items where campaign_id = c.id and product_id is not null
    union select product_id from public.inventory_movements where campaign_id = c.id and product_id is not null
  ), upd as (
    update public.products p set sale_mode = 'normal'
     where p.id in (select product_id from prods) and p.sale_mode = 'preorder'
       and not exists (select 1 from public.preorder_products pp join public.preorder_campaigns oc on oc.id = pp.campaign_id
                        where pp.product_id = p.id and oc.id <> c.id and oc.status in ('active', 'paused'))
    returning p.name)
  select coalesce(array_agg(name order by name), '{}') into v_released from upd;

  -- 2. La campaña deja de tener productos (los límites por talla × color se van en cascada).
  delete from public.preorder_products where campaign_id = c.id;

  select count(*) into v_orders from public.orders where campaign_id = c.id;
  v_keep := v_orders > 0 or exists (select 1 from public.order_items where campaign_id = c.id);
  if v_keep then
    -- 3a. Tiene pedidos: se conserva archivada para no perder su historial.
    update public.preorder_campaigns set status = 'archived',
           closed_reason = coalesce(nullif(closed_reason, ''), 'cierre manual') || ' · eliminada (se conserva por sus pedidos)'
     where id = c.id;
  else
    -- 3b. Sin pedidos: se borra. Se quita de los códigos promocionales.
    select coalesce(array_agg(code order by code), '{}') into v_promos
      from public.promo_codes where campaign_ids = array[c.id] and status = 'active';
    update public.promo_codes set campaign_ids = array_remove(campaign_ids, c.id),
           status = case when campaign_ids = array[c.id] and status = 'active' then 'inactive' else status end
     where c.id = any (campaign_ids);
    delete from public.preorder_campaigns where id = c.id;
  end if;

  perform public._audit('delete', 'preorder_campaigns', c.id::text, v_snapshot || jsonb_build_object('released_products', to_jsonb(v_released)));
  return jsonb_build_object(
    'deleted', not v_keep,
    'kept_archived', v_keep,
    'orders', v_orders,
    'released', to_jsonb(v_released),
    'promos_deactivated', to_jsonb(coalesce(v_promos, '{}')));
end; $$;

revoke all on function public.admin_campaign_delete(uuid, text) from public, anon;
grant execute on function public.admin_campaign_delete(uuid, text) to authenticated;
