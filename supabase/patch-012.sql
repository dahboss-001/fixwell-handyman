create or replace function protect_application_status() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not is_admin() then
    if tg_op = 'INSERT' then
      new.status := 'pending';
    elsif new.status is distinct from old.status then
      new.status := old.status;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_protect_app_status on artisan_applications;
create trigger trg_protect_app_status before insert or update on artisan_applications
  for each row execute function protect_application_status();
